#Requires -Version 7.4

<#
.SYNOPSIS
Runs one role of the Azure VM disruption monitor, or a one-time diagnostic.
.DESCRIPTION
Collect saves VM-local Scheduled Events; Dispatch delivers saved records to
Service Bus. They run in separate processes so a slow delivery does not block
event polling. Neither role approves maintenance or restarts the server.
.PARAMETER Mode
Collect or Dispatch runs continuously unless RunOnce is used.
Check tests local prerequisites; Test saves a clearly labeled synthetic event.
.PARAMETER ServiceBusNamespace
Destination namespace name only, without https:// or .servicebus.windows.net.
.PARAMETER QueueName
Existing queue name configured by the Terraform deployment.
.PARAMETER StateDirectory
Local spool/log folder created with restricted permissions by the installer.
.PARAMETER PollSeconds
Pause between cycles, not a guaranteed polling interval; request time adds delay.
.PARAMETER MaxSpoolFiles
Maximum notification JSON file count, including retained Sent markers.
.PARAMETER MaxSpoolMB
Conservative notification-file size limit; it does not reserve disk space.
.PARAMETER RunOnce
Runs one Collect/Dispatch cycle and exits. This can save or send real messages;
it is not a dry run. Dispatch failures must also be checked in logs/pending files.
.EXAMPLE
.\Start-VmDisruptionMonitor.ps1 -Mode Check -ServiceBusNamespace mynamespace -QueueName vm-disruptions
Checks metadata, token retrieval, DNS and a temporary local write, not delivery.
.EXAMPLE
.\Start-VmDisruptionMonitor.ps1 -Mode Test -ServiceBusNamespace mynamespace -QueueName vm-disruptions
Saves a test event for the dispatcher. It can send real email/create a test case.
.NOTES
Use the installer for normal operation. See docs/09-Troubleshooting.md and
docs/07-Operations.md for troubleshooting and the difference between a running
task, queue acceptance and actual notification.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Collect','Dispatch','Check','Test')][string]$Mode,
    [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z][a-zA-Z0-9-]{4,48}[a-zA-Z0-9]$')][string]$ServiceBusNamespace,
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]{0,49}$')][string]$QueueName,
    [string]$StateDirectory = (Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'AzureVmDisruptionCollector'),
    [ValidateRange(1,60)][int]$PollSeconds = 1,
    [ValidateRange(100,100000)][int]$MaxSpoolFiles = 10000,
    [ValidateRange(10,10240)][int]$MaxSpoolMB = 100,
    [switch]$RunOnce
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# Load the companion file, not a machine-wide module with a similar name.
Import-Module (Join-Path $PSScriptRoot 'VmDisruption.psm1') -Force -DisableNameChecking
if (-not [Environment]::Is64BitProcess) { throw 'Run this collector in 64-bit PowerShell 7.4 or newer.' }
if (-not (Test-Path -LiteralPath $StateDirectory -PathType Container)) {
    throw "State directory does not exist: $StateDirectory. Run Install-VmDisruptionMonitor.ps1 first."
}
$lockStream = $null
try {
    # One writer per role, including manually started copies.
    # The open handle is the lock. A leftover empty .lock file is not itself
    # evidence of a stuck process; stop the matching task before manual use.
    $lockStream = [System.IO.File]::Open((Join-Path $StateDirectory "$Mode.lock"), 'OpenOrCreate', 'ReadWrite', 'None')
    if ($Mode -eq 'Check') {
        # This brief probe checks today's write permissions, not future free space.
        # Cleanup runs even when a write fails; no notification is enqueued here.
        $probe = Join-Path $StateDirectory "$([guid]::NewGuid().ToString('N')).probe"
        try { [System.IO.File]::WriteAllText($probe, 'preflight') }
        finally { if (Test-Path -LiteralPath $probe) { Remove-Item -LiteralPath $probe } }
        $identity = Get-VmIdentity
        $null = Get-VmScheduledEvents
        $null = Get-ServiceBusToken
        $null = Resolve-DnsName "$ServiceBusNamespace.servicebus.windows.net" -ErrorAction Stop
        "Checks passed for $($identity.resourceId). IMDS/token/DNS and temporary write checked. First Scheduled Events activation may take up to five minutes; an empty response does not prove full activation. Queue send authorization and end-to-end notification are NOT proven; use -Mode Test."
        return
    }
    if ($Mode -eq 'Test') {
        # A unique test event exercises the normal spool/delivery route without
        # asking Azure to create maintenance. Dispatch must be running to send it.
        $identity = Get-VmIdentity
        $event = @{
            EventId = "test-$([guid]::NewGuid())"; EventType = 'Reboot'; EventStatus = 'Scheduled'
            Resources = @($identity.name); NotBefore = [datetimeoffset]::UtcNow.AddMinutes(15).ToString('o')
            Description = 'Synthetic notification test only; no maintenance was requested.'
            EventSource = 'User'; DurationInSeconds = -1
        }
        $notification = New-VmNotification -Event $event -Identity $identity -IsTest
        $null = Save-VmNotification -Notification $notification -StateDirectory $StateDirectory -MaxSpoolFiles $MaxSpoolFiles -MaxSpoolBytes ($MaxSpoolMB * 1MB)
        "Saved synthetic notification $($notification.notificationId). The dispatcher must deliver it. No reboot or Azure maintenance was requested."
        return
    }
    $identity = $null
    $lastCleanup = [datetimeoffset]::MinValue
    $lastStatus = [datetimeoffset]::MinValue
    do {
        try {
            if ($Mode -eq 'Collect') {
                # VM identity is stable for this process. Events are refreshed
                # each cycle, filtered to this VM, then saved before network send.
                if (-not $identity) { $identity = Get-VmIdentity }
                $null = Save-VmScheduledEvents -Events @(Get-VmScheduledEvents) -Identity $identity -StateDirectory $StateDirectory -MaxSpoolFiles $MaxSpoolFiles -MaxSpoolBytes ($MaxSpoolMB * 1MB)
            }
            else {
                # Dispatch checks each record's persisted retry time. Cleanup
                # removes only old Sent markers, never failed/Pending messages.
                $null = Send-SpoolBatch -StateDirectory $StateDirectory -ServiceBusNamespace $ServiceBusNamespace -QueueName $QueueName
                if ([datetimeoffset]::UtcNow -gt $lastCleanup.AddHours(1)) {
                    Remove-OldSentRecords -StateDirectory $StateDirectory
                    $lastCleanup = [datetimeoffset]::UtcNow
                }
            }
            if ([datetimeoffset]::UtcNow -gt $lastStatus.AddMinutes(1)) {
                # A recent status file means the loop ran, not that every send
                # succeeded. Also inspect Pending records and Dispatch.log.
                Write-AtomicJson -Path (Join-Path $StateDirectory "$Mode.status") -Value @{
                    mode = $Mode; processId = $PID; lastLoopUtc = [datetimeoffset]::UtcNow.ToString('o')
                }
                $lastStatus = [datetimeoffset]::UtcNow
            }
        }
        catch {
            # Continuous tasks stay alive after a recoverable cycle error.
            # A one-cycle troubleshooting run instead exposes the error to callers.
            Write-CollectorLog -StateDirectory $StateDirectory -Component $Mode -Message $_.Exception.Message
            if ($RunOnce) { throw }
            # IMDS failures must not produce a hot loop.
            Start-Sleep -Seconds 10
        }
        if (-not $RunOnce) { Start-Sleep -Seconds $PollSeconds }
    } while (-not $RunOnce)
}
# Releasing this handle allows a replacement/manual process to take this role.
finally { if ($lockStream) { $lockStream.Dispose() } }
