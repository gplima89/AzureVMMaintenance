#Requires -Version 7.4
#Requires -RunAsAdministrator

<#
.SYNOPSIS
Installs or updates the collector's files and two SYSTEM scheduled tasks.
.DESCRIPTION
Run in elevated 64-bit PowerShell 7.4+ with both companion files beside this
installer. Existing spool records are preserved. This does not deploy Azure
resources, enable VM identity, grant queue access or authorize Microsoft 365.
.PARAMETER ServiceBusNamespace
Existing Service Bus namespace name only, without the hostname suffix.
.PARAMETER QueueName
Existing destination queue; must match the central deployment.
.PARAMETER Start
Starts tasks immediately. Without it, startup/periodic triggers can still start
the tasks; omitting Start does not create a permanently disabled installation.
.EXAMPLE
.\Install-VmDisruptionMonitor.ps1 -ServiceBusNamespace mynamespace -QueueName vm-disruptions -WhatIf
Previews installation without changing files, permissions or scheduled tasks.
.EXAMPLE
.\Install-VmDisruptionMonitor.ps1 -ServiceBusNamespace mynamespace -QueueName vm-disruptions -Start
Installs/updates and starts collection and delivery. Run a synthetic test next.
.NOTES
Keep destination settings consistent during upgrades. Pending local messages
will be sent to the configured destination; review before changing environments.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z][a-zA-Z0-9-]{4,48}[a-zA-Z0-9]$')][string]$ServiceBusNamespace,
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]{0,49}$')][string]$QueueName,
    [switch]$Start
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows -or -not [Environment]::Is64BitProcess) { throw 'This installer requires 64-bit Windows PowerShell 7.4+.' }
$installDirectory = Join-Path $env:ProgramFiles 'AzureVmDisruptionCollector'
$stateDirectory = Join-Path $env:ProgramData 'AzureVmDisruptionCollector'
# Reuse the PowerShell 7 executable running this installer. Do not silently fall
# back to Windows PowerShell 5.1 when Task Scheduler starts the monitor.
$pwsh = Join-Path $PSHOME 'pwsh.exe'
foreach ($file in @('VmDisruption.psm1','Start-VmDisruptionMonitor.ps1')) {
    if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot $file))) { throw "Missing companion file: $file." }
}
# All installation changes follow this gate, enabling -WhatIf and -Confirm.
if (-not $PSCmdlet.ShouldProcess("$installDirectory and $stateDirectory", 'Install/update collector files, restricted ACLs and two SYSTEM scheduled tasks')) { return }
foreach ($directory in @($installDirectory, $stateDirectory)) {
    $null = New-Item -ItemType Directory -Path $directory -Force
    $acl = [System.Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    # Well-known SIDs avoid dependence on localized Windows account names:
    # S-1-5-18 = SYSTEM; S-1-5-32-544 = local Administrators.
    foreach ($sid in @('S-1-5-18','S-1-5-32-544')) {
        $rule = [System.Security.AccessControl.FileSystemAccessRule]::new(
            [System.Security.Principal.SecurityIdentifier]::new($sid),
            'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $directory -AclObject $acl
}
# Stop only this project's named tasks before replacing files. An update creates
# a brief collection gap, so use the pilot/change process in docs/06-LargeScale.md.
foreach ($mode in @('Collect','Dispatch')) {
    $existing = Get-ScheduledTask -TaskName "AzureVmDisruption-$mode" -ErrorAction SilentlyContinue
    if ($existing) {
        Stop-ScheduledTask -TaskName $existing.TaskName
        $deadline = [datetime]::UtcNow.AddSeconds(30)
        do {
            $taskState = (Get-ScheduledTask -TaskName $existing.TaskName).State
            if ($taskState -ne 'Running') { break }
            Start-Sleep -Seconds 1
        } while ([datetime]::UtcNow -lt $deadline)
        if ($taskState -eq 'Running') { throw "Task $($existing.TaskName) did not stop; installation aborted." }
    }
}
# Keep ProgramData/spool intact. Only the runner and module are copied into
# Program Files; the installer itself is not needed for steady-state operation.
foreach ($file in @('VmDisruption.psm1','Start-VmDisruptionMonitor.ps1')) {
    $source = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot $file)).Path
    $destination = Join-Path $installDirectory $file
    if ($source -ne $destination) { Copy-Item -LiteralPath $source -Destination $destination -Force }
}
# Register once so offline collection/delivery errors can appear in the Windows
# Application log as event 4101, even when central connectivity is unavailable.
if (-not [System.Diagnostics.EventLog]::SourceExists('AzureVmDisruptionCollector')) {
    [System.Diagnostics.EventLog]::CreateEventSource('AzureVmDisruptionCollector', 'Application')
}
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
# Each task is a long-lived loop. Prevent duplicate instances and restart exited
# processes; these settings do not detect a hung process or prove queue delivery.
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -ExecutionTimeLimit ([timespan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
# The periodic trigger recovers stopped/exited tasks without a reboot. Therefore
# a maintenance pause must disable AND stop tasks, not merely stop them once.
$triggers = @(
    (New-ScheduledTaskTrigger -AtStartup),
    (New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5))
)
foreach ($mode in @('Collect','Dispatch')) {
    # Separate Collect/Dispatch tasks isolate fast local polling from slower
    # outbound requests. Both refer to the same protected spool folder.
    $arguments = '-NoLogo -NoProfile -NonInteractive -File "{0}" -Mode {1} -ServiceBusNamespace "{2}" -QueueName "{3}" -StateDirectory "{4}"' -f (Join-Path $installDirectory 'Start-VmDisruptionMonitor.ps1'), $mode, $ServiceBusNamespace, $QueueName, $stateDirectory
    $action = New-ScheduledTaskAction -Execute $pwsh -Argument $arguments -WorkingDirectory $installDirectory
    $null = Register-ScheduledTask -TaskName "AzureVmDisruption-$mode" -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force
    if ($Start) { Start-ScheduledTask -TaskName "AzureVmDisruption-$mode" }
}
"Installed two tasks. Start requested: $Start. Without -Start, the next periodic trigger or reboot starts them. Use the documented preflight and synthetic test before relying on notifications."
