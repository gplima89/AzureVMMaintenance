#Requires -Version 7.4

<#
.SYNOPSIS
Runs the collector's dependency-free offline regression tests.
.DESCRIPTION
Uses fake VM/event responses and replaces network functions for each case.
Does not contact Azure, install tasks, send mail or write real Windows events.
Each PASS/FAIL label describes the behavior being checked; any failure exits 1.
.EXAMPLE
pwsh -NoProfile -File .\tests\Test-Collector.ps1
#>
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$modulePath = Join-Path $PSScriptRoot '..\scripts\VmDisruption.psm1'
$script:Failed = 0
$script:Passed = 0
$root = Join-Path ([System.IO.Path]::GetTempPath()) "VmDisruptionTests-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $root

function Assert-True {
    # Throwing here marks only the current test as failed; later tests still run.
    param([bool]$Condition, [string]$Message = 'Assertion failed.')
    if (-not $Condition) { throw $Message }
}

function Assert-Throws {
    # An expected failure is part of the contract (for example corrupt JSON).
    # Check its message too, so an unrelated failure cannot satisfy the test.
    param([scriptblock]$Body, [string]$Pattern = '*')
    try { & $Body }
    catch {
        if ($_.Exception.Message -notlike $Pattern) { throw "Unexpected error: $($_.Exception.Message)" }
        return
    }
    throw 'Expected an exception, but none was raised.'
}

function Test-Case {
    # Reload module caches and isolate disk writes for each case. Fake functions
    # below are test replacements, not fallbacks used by the production scripts.
    param([string]$Name, [scriptblock]$Body)
    $directory = Join-Path $root ([guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $directory
    $module = Import-Module $modulePath -Force -PassThru -DisableNameChecking
    # All network paths fail closed unless explicitly replaced by a fixture.
    & $module {
        function script:Invoke-CollectorHttp { throw 'Unexpected network request in offline test.' }
        function script:Write-CollectorLog { param($StateDirectory,$Message,$Level,$Component) }
    }
    try {
        & $Body $module $directory
        $script:Passed++
        "PASS: $Name"
    }
    catch {
        $script:Failed++
        "FAIL: $Name -- $($_.Exception.Message)"
        [Console]::Error.WriteLine($_.ScriptStackTrace)
    }
}

# Shared fixtures model one Azure VM and a maintenance warning. Tests clone
# these dictionaries before changing them so cases do not contaminate one another.
$identity = @{
    resourceId = '/subscriptions/sub1/resourceGroups/rg1/providers/Microsoft.Compute/virtualMachines/server1'
    vmId = 'vm-guid'; name = 'server1'; subscriptionId = 'sub1'; resourceGroupName = 'rg1'; location = 'eastus2'
}
$event = @{
    EventId = 'event1'; EventType = 'Reboot'; EventStatus = 'Scheduled'
    Resources = @('server1'); NotBefore = '2026-12-09T12:00:00Z'
}
try {
    Test-Case 'All scripts parse in PowerShell 7' {
        param($module,$directory)
        foreach ($file in (Get-ChildItem (Join-Path $PSScriptRoot '..\scripts') -File)) {
            $tokens = $null; $errors = $null
            $null = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
            if ($errors.Count -gt 0) { throw ($errors.Message -join '; ') }
        }
    }
    Test-Case 'Notification IDs are stable and status-specific' {
        param($module,$directory)
        $a = New-VmNotification -Event $event -Identity $identity
        $b = New-VmNotification -Event $event -Identity $identity
        Assert-True ($a.notificationId -ceq $b.notificationId)
        Assert-True ($a.notificationId -match '^[a-f0-9]{64}$')
        $changed = $event.Clone(); $changed.EventStatus = 'Started'
        $c = New-VmNotification -Event $changed -Identity $identity
        Assert-True ($a.notificationId -cne $c.notificationId)
        Assert-True ($a.earliestImpactUtc -like '2026-12-09T12:00:00*')
    }
    Test-Case 'Schema 2 preserves description, initiator and exact duration semantics' {
        param($module,$directory)
        $detailed = $event.Clone()
        $detailed.Description = 'Host server is undergoing maintenance.'
        $detailed.EventSource = 'Platform'
        foreach ($duration in @(-1,0,9)) {
            $detailed.DurationInSeconds = $duration
            $notification = New-VmNotification -Event $detailed -Identity $identity
            Assert-True ($notification.schemaVersion -eq 2)
            Assert-True ($notification.description -ceq $detailed.Description)
            Assert-True ($notification.eventSource -ceq 'Platform')
            Assert-True ($notification.durationInSeconds -eq $duration)
            $roundTrip = $notification | ConvertTo-Json -Compress | ConvertFrom-Json -AsHashtable
            Assert-True ($roundTrip.durationInSeconds -eq $duration)
        }
        $notification = New-VmNotification -Event $event -Identity $identity
        Assert-True ($null -eq $notification.description -and $null -eq $notification.eventSource -and $null -eq $notification.durationInSeconds)
    }
    Test-Case 'Each meaningful same-status change creates a distinct revision' {
        param($module,$directory)
        $base = New-VmNotification -Event $event -Identity $identity
        $changes = @{
            NotBefore = '2026-12-09T13:00:00Z'
            Description = 'Emergency host repair.'
            EventSource = 'User'
            DurationInSeconds = 0
            EventType = 'Redeploy'
        }
        foreach ($field in $changes.Keys) {
            $revised = $event.Clone(); $revised[$field] = $changes[$field]
            $notification = New-VmNotification -Event $revised -Identity $identity
            Assert-True ($base.eventId -eq $notification.eventId -and $base.eventStatus -eq $notification.eventStatus)
            Assert-True ($base.notificationId -cne $notification.notificationId) "Change to $field was not detected."
            Assert-True ($notification.notificationId -ceq (New-VmNotification -Event $revised -Identity $identity).notificationId)
        }
    }
    Test-Case 'Equivalent UTC timestamps and optional null values do not create revisions' {
        param($module,$directory)
        $base = New-VmNotification -Event $event -Identity $identity
        $equivalent = $event.Clone()
        $equivalent.NotBefore = 'Wed, 09 Dec 2026 12:00:00 GMT'
        $equivalent.Description = $null; $equivalent.EventSource = $null; $equivalent.DurationInSeconds = $null
        $equivalent.DocumentIncarnation = 999
        $notification = New-VmNotification -Event $equivalent -Identity $identity
        Assert-True ($base.notificationId -ceq $notification.notificationId)
    }
    Test-Case 'Invalid optional event fields fail instead of inventing metadata' {
        param($module,$directory)
        foreach ($duration in @(-2,1.5,'9',2147483648)) {
            $invalid = $event.Clone(); $invalid.DurationInSeconds = $duration
            Assert-Throws { New-VmNotification -Event $invalid -Identity $identity } '*DurationInSeconds must be*'
        }
        foreach ($field in @('Description','EventSource')) {
            $invalid = $event.Clone(); $invalid[$field] = @('not','a string')
            Assert-Throws { New-VmNotification -Event $invalid -Identity $identity } '*must be a string or null*'
        }
    }
    Test-Case 'Events for other VMs are not forwarded' {
        param($module,$directory)
        $other = $event.Clone(); $other.Resources = @('server2')
        Assert-True ($null -eq (New-VmNotification -Event $other -Identity $identity))
    }
    Test-Case 'Grouped events include only a locally affected VM' {
        param($module,$directory)
        $grouped = $event.Clone(); $grouped.Resources = @('server2','SERVER1')
        Assert-True ($null -ne (New-VmNotification -Event $grouped -Identity $identity))
    }
    Test-Case 'VMSS numeric instance suffix alone cannot select another VM' {
        param($module,$directory)
        $vmss = $identity.Clone()
        $vmss.resourceId = '/subscriptions/sub1/resourceGroups/rg1/providers/Microsoft.Compute/virtualMachineScaleSets/pool/virtualMachines/0'
        $vmss.name = 'pool_0'; $vmss.vmScaleSetName = 'pool'
        $own = $event.Clone(); $own.Resources = @('pool_0')
        Assert-True ($null -ne (New-VmNotification -Event $own -Identity $vmss))
        $other = $event.Clone(); $other.Resources = @('pool_1')
        Assert-True ($null -eq (New-VmNotification -Event $other -Identity $vmss))
    }
    Test-Case 'Invalid timestamps, missing fields and unknown statuses fail explicitly' {
        param($module,$directory)
        $bad = $event.Clone(); $bad.NotBefore = 'not-a-date'
        Assert-Throws { New-VmNotification -Event $bad -Identity $identity } '*invalid NotBefore*'
        $bad = $event.Clone(); $bad.EventId = ''
        Assert-Throws { New-VmNotification -Event $bad -Identity $identity } '*missing EventId*'
        $bad = $event.Clone(); $bad.EventStatus = 'Unexpected'
        Assert-Throws { New-VmNotification -Event $bad -Identity $identity } '*Unsupported*'
        $noTime = $event.Clone(); $noTime.Remove('NotBefore')
        Assert-True ($null -eq (New-VmNotification -Event $noTime -Identity $identity).earliestImpactUtc)
    }
    Test-Case 'Scheduled Events is GET only; empty results are valid' {
        param($module,$directory)
        & $module {
            function script:Invoke-CollectorHttp {
                param($Uri,$Method = 'GET',[switch]$Metadata,$Headers)
                if ($Method -ne 'GET' -or -not $Metadata -or $Headers.Metadata -ne 'true') { throw 'Unsafe IMDS request.' }
                @{ Content = '{"DocumentIncarnation":1,"Events":[]}' }
            }
        }
        Assert-True (@(Get-VmScheduledEvents).Count -eq 0)
    }
    Test-Case 'Initial activation allows 130 seconds, then returns to ten-second requests' {
        param($module,$directory)
        & $module {
            $script:Timeouts = [System.Collections.Generic.List[int]]::new()
            function script:Invoke-CollectorHttp {
                param($Uri,$Method = 'GET',[switch]$Metadata,$Headers,$TimeoutSeconds)
                if ($Uri -notlike '*api-version=2020-07-01' -or $Method -ne 'GET' -or -not $Metadata) { throw 'Unexpected Scheduled Events API request.' }
                $script:Timeouts.Add($TimeoutSeconds)
                @{ Content = '{"Events":[]}' }
            }
        }
        $null = Get-VmScheduledEvents
        $null = Get-VmScheduledEvents
        $timeouts = & $module { $script:Timeouts.ToArray() }
        Assert-True ($timeouts.Count -eq 2 -and $timeouts[0] -eq 130 -and $timeouts[1] -eq 10)
    }
    Test-Case 'A failed activation is not marked ready and subsequent calls retain warm-up timeout' {
        param($module,$directory)
        & $module {
            $script:Timeouts = [System.Collections.Generic.List[int]]::new()
            function script:Invoke-CollectorHttp {
                param($Uri,$Method = 'GET',[switch]$Metadata,$Headers,$TimeoutSeconds)
                $script:Timeouts.Add($TimeoutSeconds)
                if ($script:Timeouts.Count -eq 1) { throw 'Activation transport fixture.' }
                @{ Content = '{"Events":[]}' }
            }
        }
        Assert-Throws { Get-VmScheduledEvents } '*Activation transport fixture*'
        $null = Get-VmScheduledEvents
        $timeouts = & $module { $script:Timeouts.ToArray() }
        Assert-True ($timeouts[0] -eq 130 -and $timeouts[1] -eq 130)
    }
    Test-Case 'Malformed Scheduled Events responses are not treated as an empty result' {
        param($module,$directory)
        & $module { function script:Invoke-CollectorHttp { @{ Content = '{"Events":null}' } } }
        Assert-Throws { Get-VmScheduledEvents } '*Events array*'
        & $module { function script:Invoke-CollectorHttp { @{ Content = 'not json' } } }
        Assert-Throws { Get-VmScheduledEvents } '*malformed JSON*'
    }
    Test-Case 'Spool saves once and creates no unfinished temporary files' {
        param($module,$directory)
        $notification = New-VmNotification -Event $event -Identity $identity
        Assert-True (Save-VmNotification -Notification $notification -StateDirectory $directory)
        Assert-True (-not (Save-VmNotification -Notification $notification -StateDirectory $directory))
        Assert-True (@(Get-ChildItem $directory -Filter '*.json').Count -eq 1)
        Assert-True (@(Get-ChildItem $directory -Filter '*.tmp').Count -eq 0)
    }
    Test-Case 'Same-status revisions are separately spooled and exact repeats are suppressed' {
        param($module,$directory)
        Assert-True ((Save-VmScheduledEvents -Events @($event) -Identity $identity -StateDirectory $directory) -eq 1)
        $revised = $event.Clone(); $revised.NotBefore = '2026-12-09T14:00:00Z'
        Assert-True ((Save-VmScheduledEvents -Events @($revised) -Identity $identity -StateDirectory $directory) -eq 1)
        Assert-True ((Save-VmScheduledEvents -Events @($revised) -Identity $identity -StateDirectory $directory) -eq 0)
        Assert-True (@(Get-ChildItem $directory -Filter '*.json').Count -eq 2)
    }
    Test-Case 'Preview advisories warn once while present and do not block GA events' {
        param($module,$directory)
        & $module {
            $script:LogEntries = [System.Collections.Generic.List[object]]::new()
            function script:Write-CollectorLog {
                param($StateDirectory,$Message,$Level,$Component)
                $script:LogEntries.Add(@{ Message = $Message; Level = $Level })
            }
        }
        $preview = $event.Clone()
        $preview.EventId = 'preview1'; $preview.EventType = 'SpotRebalanceRecommendation'; $preview.EventStatus = 'Advisory'
        Assert-True ((Save-VmScheduledEvents -Events @($preview,$event) -Identity $identity -StateDirectory $directory) -eq 1)
        Assert-True ((Save-VmScheduledEvents -Events @($preview,$event) -Identity $identity -StateDirectory $directory) -eq 0)
        $logs = @(& $module { $script:LogEntries.ToArray() })
        Assert-True ($logs.Count -eq 1 -and $logs[0].Level -eq 'Warning')
        Assert-True ($logs[0].Message -like '*Ignored preview*GA 2020-07-01*')
        Assert-True (@(Get-ChildItem $directory -Filter '*.json').Count -eq 1)
        $null = Save-VmScheduledEvents -Events @() -Identity $identity -StateDirectory $directory
        Assert-True ((& $module { $script:ReportedAdvisoryIds.Count }) -eq 0)
    }
    Test-Case 'An invalid event is reported but does not prevent subsequent valid events being saved' {
        param($module,$directory)
        & $module {
            $script:LogEntries = [System.Collections.Generic.List[object]]::new()
            function script:Write-CollectorLog {
                param($StateDirectory,$Message,$Level,$Component)
                $script:LogEntries.Add(@{ Message = $Message })
            }
        }
        $invalid = $event.Clone(); $invalid.EventStatus = 'Unexpected'
        Assert-Throws { Save-VmScheduledEvents -Events @($invalid,$event) -Identity $identity -StateDirectory $directory } '*1 scheduled event(s) could not be processed*'
        Assert-True (@(Get-ChildItem $directory -Filter '*.json').Count -eq 1)
        $logs = @(& $module { $script:LogEntries.ToArray() })
        Assert-True ($logs.Count -eq 1 -and $logs[0].Message -like '*Unsupported Scheduled Events status*')
    }
    Test-Case 'Legacy schema 1 spool records are preserved during upgrade' {
        param($module,$directory)
        $legacy = New-VmNotification -Event $event -Identity $identity
        $legacy.schemaVersion = 1
        foreach ($field in @('description','eventSource','durationInSeconds')) { $legacy.Remove($field) }
        $null = Save-VmNotification -Notification $legacy -StateDirectory $directory
        $path = Join-Path $directory "$($legacy.notificationId).json"
        $record = Read-SpoolRecord -Path $path
        Assert-True ($record.notification.schemaVersion -eq 1 -and $record.state -eq 'Pending')
        Assert-True (-not $record.notification.ContainsKey('durationInSeconds'))
    }
    Test-Case 'Full spool fails without deleting pending messages' {
        param($module,$directory)
        $a = New-VmNotification -Event $event -Identity $identity
        $null = Save-VmNotification -Notification $a -StateDirectory $directory
        $other = $event.Clone(); $other.EventId = 'event2'
        $b = New-VmNotification -Event $other -Identity $identity
        Assert-Throws { Save-VmNotification -Notification $b -StateDirectory $directory -MaxSpoolFiles 1 } '*capacity reached*'
        Assert-True (@(Get-ChildItem $directory -Filter '*.json').Count -eq 1)
    }
    Test-Case 'Successful HTTP 201 delivery marks sent and suppresses repeat delivery' {
        param($module,$directory)
        $notification = New-VmNotification -Event $event -Identity $identity
        $null = Save-VmNotification -Notification $notification -StateDirectory $directory
        & $module {
            $script:Calls = 0
            function script:Get-ServiceBusToken { 'fixture-token' }
            function script:Invoke-CollectorHttp {
                param($Uri,$Method,$Headers,$Body)
                if ($Uri -ne 'https://testnamespace.servicebus.windows.net/events/messages' -or $Method -ne 'POST') { throw 'Unexpected destination.' }
                $payload = $Body | ConvertFrom-Json
                $broker = $Headers.BrokerProperties | ConvertFrom-Json
                if ($broker.MessageId -cne $payload.notificationId -or $Headers.Authorization -ne 'Bearer fixture-token') { throw 'Invalid send contract.' }
                $script:Calls++
                @{ StatusCode = 201 }
            }
        }
        Assert-True ((Send-SpoolBatch -StateDirectory $directory -ServiceBusNamespace testnamespace -QueueName events) -eq 1)
        Assert-True ((Send-SpoolBatch -StateDirectory $directory -ServiceBusNamespace testnamespace -QueueName events) -eq 0)
        Assert-True ((& $module { $script:Calls }) -eq 1)
        $record = Read-SpoolRecord (Join-Path $directory "$($notification.notificationId).json")
        Assert-True ($record.state -eq 'Sent' -and $null -ne $record.sentUtc)
    }
    Test-Case 'Throttled delivery remains pending and honors Retry-After' {
        param($module,$directory)
        $notification = New-VmNotification -Event $event -Identity $identity
        $null = Save-VmNotification -Notification $notification -StateDirectory $directory
        & $module {
            function script:Get-ServiceBusToken { 'fixture-token' }
            function script:Invoke-CollectorHttp {
                $failure = [Exception]::new('HTTP 429 fixture')
                $failure.Data['StatusCode'] = 429
                $failure.Data['RetryAfter'] = '600'
                throw $failure
            }
        }
        Assert-True ((Send-SpoolBatch -StateDirectory $directory -ServiceBusNamespace testnamespace -QueueName events) -eq 0)
        $record = Read-SpoolRecord (Join-Path $directory "$($notification.notificationId).json")
        Assert-True ($record.state -eq 'Pending' -and $record.attempts -eq 1)
        Assert-True (([datetimeoffset]$record.nextAttemptUtc - [datetimeoffset]::UtcNow).TotalSeconds -gt 590)
    }
    Test-Case 'Authorization errors are not immediately retried' {
        param($module,$directory)
        $failure = [Exception]::new('HTTP 403')
        $failure.Data['StatusCode'] = 403
        Assert-True ((Get-DeliveryRetrySeconds -Attempts 1 -Exception $failure) -eq 900)
    }
    Test-Case 'Transport backoff is bounded and date-form Retry-After is respected' {
        param($module,$directory)
        $failure = [Exception]::new('transport')
        $delay = Get-DeliveryRetrySeconds -Attempts 100 -Exception $failure
        Assert-True ($delay -le 304 -and $delay -ge 256)
        $failure.Data['RetryAfter'] = [datetimeoffset]::UtcNow.AddMinutes(20).ToString('R')
        Assert-True ((Get-DeliveryRetrySeconds -Attempts 1 -Exception $failure) -gt 1100)
    }
    Test-Case 'Corrupt spool records stop processing rather than disappearing' {
        param($module,$directory)
        $path = Join-Path $directory ('a' * 64 + '.json')
        [System.IO.File]::WriteAllText($path, '{bad-json')
        Assert-Throws { Read-SpoolRecord $path } '*Cannot read spool record*'
        Assert-True (Test-Path -LiteralPath $path)
    }
    Test-Case 'Cleanup removes only old sent records and preserves pending records' {
        param($module,$directory)
        $a = New-VmNotification -Event $event -Identity $identity
        $null = Save-VmNotification -Notification $a -StateDirectory $directory
        $aPath = Join-Path $directory "$($a.notificationId).json"
        $record = Read-SpoolRecord $aPath
        $record.state = 'Sent'; $record.sentUtc = [datetimeoffset]::UtcNow.AddDays(-15).ToString('o')
        Write-AtomicJson -Path $aPath -Value $record
        $other = $event.Clone(); $other.EventId = 'pending'
        $b = New-VmNotification -Event $other -Identity $identity
        $null = Save-VmNotification -Notification $b -StateDirectory $directory
        Remove-OldSentRecords -StateDirectory $directory
        Assert-True (-not (Test-Path -LiteralPath $aPath))
        Assert-True (Test-Path -LiteralPath (Join-Path $directory "$($b.notificationId).json"))
    }
    Test-Case 'Synthetic notifications are explicitly labeled' {
        param($module,$directory)
        Assert-True ((New-VmNotification -Event $event -Identity $identity -IsTest).isTest)
        Assert-True (-not (New-VmNotification -Event $event -Identity $identity).isTest)
    }
}
finally {
    Remove-Module VmDisruption -ErrorAction SilentlyContinue
    # Only this test run's explicitly created temporary directory is removed.
    Remove-Item -LiteralPath $root -Recurse -Force
}
"Results: $script:Passed passed; $script:Failed failed."
if ($script:Failed -gt 0) { exit 1 }
