#Requires -Version 7.4
# Shared helpers for the runner, not an installer or a background service.
# "Spool" below means the local folder of pending notifications and sent markers.
# Importing this module defines functions; the runner decides which ones to call.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# These caches belong to this PowerShell process only. No token is saved to disk.
$script:Token = $null
$script:TokenExpires = [datetimeoffset]::MinValue
$script:ScheduledEventsReady = $false
$script:ReportedAdvisoryIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

function Invoke-CollectorHttp {
    <#
    .SYNOPSIS
    Makes one HTTP request and preserves status information needed for retries.
    .DESCRIPTION
    Metadata requests bypass proxies because their endpoint is local to the VM.
    Redirects are blocked, and errors omit headers/bodies to avoid leaking tokens.
    This function does not retry; dispatch records the next attempt in the spool.
    .OUTPUTS
    A successful web response. Transport and non-2xx responses raise an error.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Uri,
        [ValidateSet('GET', 'POST')][string]$Method = 'GET',
        [hashtable]$Headers = @{},
        [string]$Body,
        [switch]$Metadata,
        [ValidateRange(1,300)][int]$TimeoutSeconds = 10
    )
    $request = @{
        Uri = $Uri; Method = $Method; Headers = $Headers
        TimeoutSec = $TimeoutSeconds; MaximumRedirection = 0; SkipHttpErrorCheck = $true
        ErrorAction = 'Stop'
    }
    if ($Metadata) { $request.NoProxy = $true }
    if ($PSBoundParameters.ContainsKey('Body')) {
        $request.Body = [System.Text.Encoding]::UTF8.GetBytes($Body)
        $request.ContentType = 'application/json; charset=utf-8'
    }
    try { $response = Invoke-WebRequest @request }
    catch {
        # Do not expose HTTP headers, tokens, or response bodies in logs.
        throw "HTTP transport failure for $Method $(([uri]$Uri).Host): $($_.Exception.GetType().Name). Check DNS, routing, proxy and TLS."
    }
    $status = [int]$response.StatusCode
    if ($status -lt 200 -or $status -ge 300) {
        # Structured exception data lets dispatch distinguish throttling from a
        # permissions problem without parsing human-readable error messages.
        $errorRecord = [System.Exception]::new("HTTP $status from $Method $(([uri]$Uri).Host).")
        $errorRecord.Data['StatusCode'] = $status
        $retryAfter = $response.Headers['Retry-After']
        if ($retryAfter) { $errorRecord.Data['RetryAfter'] = [string]($retryAfter -join ',') }
        throw $errorRecord
    }
    $response
}

function ConvertFrom-ResponseJson {
    <#
    .SYNOPSIS
    Reads a JSON response without treating missing or broken data as success.
    .DESCRIPTION
    Returns dictionaries so callers can inspect optional fields safely.
    An invalid response must not be mistaken for "no maintenance is scheduled".
    #>
    param([Parameter(Mandatory)]$Response)
    if ([string]::IsNullOrWhiteSpace($Response.Content)) { throw 'Expected a JSON response, but received an empty body.' }
    try { $Response.Content | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
    catch { throw 'The endpoint returned malformed JSON.' }
}

function Get-VmIdentity {
    <#
    .SYNOPSIS
    Reads the local VM's Azure identity and location from instance metadata.
    .DESCRIPTION
    This is resource information, not an authentication token. The resource ID
    identifies the VM, while vmId helps distinguish a deleted/recreated VM.
    Required fields are checked before any notification can be constructed.
    #>
    $response = Invoke-CollectorHttp -Uri 'http://169.254.169.254/metadata/instance/compute?api-version=2021-02-01' -Metadata -Headers @{ Metadata = 'true' }
    $compute = ConvertFrom-ResponseJson $response
    foreach ($field in @('resourceId', 'vmId', 'name', 'subscriptionId', 'resourceGroupName', 'location')) {
        if ([string]::IsNullOrWhiteSpace($compute[$field])) { throw "IMDS compute response is missing $field." }
    }
    if ($compute.resourceId -notmatch '^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.Compute/(virtualMachines/[^/]+|virtualMachineScaleSets/[^/]+/virtualMachines/[^/]+)$') {
        throw 'IMDS returned an unexpected VM resource ID.'
    }
    $compute
}

function Get-VmScheduledEvents {
    <#
    .SYNOPSIS
    Reads current maintenance notices from the GA VM-local Scheduled Events API.
    .DESCRIPTION
    Returns event dictionaries, or no objects for a valid empty Events array.
    The first valid response ends the longer request timeout, not Azure's entire
    activation window. API/JSON failures remain errors rather than empty results.
    #>
    # First activation may take two minutes. Empty successful responses do not
    # prove notifications are active; keep polling through Azure's activation window.
    $timeout = if ($script:ScheduledEventsReady) { 10 } else { 130 }
    if (-not $script:ScheduledEventsReady) {
        Write-Verbose 'Activating GA Scheduled Events: allowing 130 seconds for this request. Notifications may take up to five minutes to become available.'
    }
    $response = Invoke-CollectorHttp -Uri 'http://169.254.169.254/metadata/scheduledevents?api-version=2020-07-01' -Metadata -Headers @{ Metadata = 'true' } -TimeoutSeconds $timeout
    $document = ConvertFrom-ResponseJson $response
    if (-not $document.ContainsKey('Events') -or $document.Events -isnot [array]) {
        throw 'Scheduled Events response must contain an Events array.'
    }
    $script:ScheduledEventsReady = $true
    # Never POST to Scheduled Events: posting can approve and accelerate maintenance.
    $document.Events
}

function New-VmNotification {
    <#
    .SYNOPSIS
    Converts one Azure event into this project's schema 2 notification.
    .DESCRIPTION
    Filters out events for other VMs, normalizes timestamps, and preserves useful
    maintenance details. The content-based ID detects changed details while
    suppressing identical repeats. This function does not write or send data.
    .OUTPUTS
    An ordered notification dictionary, or no object if this VM is not affected.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Event,
        [Parameter(Mandatory)][hashtable]$Identity,
        [switch]$IsTest
    )
    foreach ($field in @('EventId', 'EventType', 'EventStatus')) {
        if ([string]::IsNullOrWhiteSpace($Event[$field])) { throw "Scheduled event is missing $field." }
    }
    if ($Event.EventStatus -notin @('Scheduled', 'Started')) {
        throw "Unsupported Scheduled Events status: $($Event.EventStatus)."
    }
    if ($Event.Resources -isnot [array] -or $Event.Resources.Count -eq 0) { throw 'Scheduled event has no Resources array.' }
    # Group-scoped IMDS responses may include events for other VMs.
    # vmId is the compute VM GUID, not necessarily a VMSS instance's numeric name.
    $names = @($Identity.name, $Identity.resourceId, ($Identity.resourceId -split '/')[-1])
    if ($Identity.ContainsKey('vmScaleSetName') -and $Identity.vmScaleSetName) {
        $names += "$($Identity.vmScaleSetName)_$(($Identity.resourceId -split '/')[-1])"
    }
    $affected = $false
    foreach ($resource in $Event.Resources) {
        if ([string]$resource -in $names) { $affected = $true; break }
    }
    if (-not $affected) { return }
    # NotBefore can be blank after maintenance starts. Null means "not supplied",
    # not "safe now"; never invent a future time for an already-started event.
    $earliest = $null
    if ($Event['NotBefore']) {
        $parsed = [datetimeoffset]::MinValue
        if (-not [datetimeoffset]::TryParse([string]$Event.NotBefore, [cultureinfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) {
            throw 'Scheduled event contains an invalid NotBefore timestamp.'
        }
        $earliest = $parsed.UtcDateTime.ToString('o')
    }
    $description = $Event['Description']
    $eventSource = $Event['EventSource']
    foreach ($field in @('Description','EventSource')) {
        if ($null -ne $Event[$field] -and $Event[$field] -isnot [string]) {
            throw "Scheduled event $field must be a string or null."
        }
    }
    $duration = $Event['DurationInSeconds']
    # Preserve Azure's distinction: null = missing, -1 = unknown/not applicable,
    # 0 = no expected availability interruption, positive = expected seconds.
    if ($null -ne $duration) {
        if (($duration -isnot [int] -and $duration -isnot [long]) -or $duration -lt -1 -or $duration -gt [int]::MaxValue) {
            throw 'Scheduled event DurationInSeconds must be an integer from -1 to 2147483647, or null.'
        }
        $duration = [long]$duration
    }
    $revision = [ordered]@{
        schemaVersion = 2
        vmResourceId = $Identity.resourceId.ToLowerInvariant()
        vmId = [string]$Identity.vmId
        eventId = [string]$Event.EventId
        eventType = [string]$Event.EventType
        eventStatus = [string]$Event.EventStatus
        earliestImpactUtc = $earliest
        description = $description
        eventSource = $eventSource
        durationInSeconds = $duration
        isTest = [bool]$IsTest
    }
    # Hash normalized event content, not the polling time or document counter.
    # Changing this input set changes deduplication behavior and requires the
    # upgrade considerations documented in docs/08-Development.md.
    $key = $revision | ConvertTo-Json -Depth 5 -Compress
    $hash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($key))).ToLowerInvariant()
    [ordered]@{
        schemaVersion = 2
        notificationId = $hash
        eventId = [string]$Event.EventId
        eventType = [string]$Event.EventType
        eventStatus = [string]$Event.EventStatus
        vmResourceId = [string]$Identity.resourceId
        vmId = [string]$Identity.vmId
        vmName = [string]$Identity.name
        subscriptionId = [string]$Identity.subscriptionId
        resourceGroup = [string]$Identity.resourceGroupName
        location = [string]$Identity.location
        earliestImpactUtc = $earliest
        description = $description
        eventSource = $eventSource
        durationInSeconds = $duration
        observedUtc = [datetimeoffset]::UtcNow.ToString('o')
        source = 'AzureScheduledEvents'
        isTest = [bool]$IsTest
    }
}

function Save-VmScheduledEvents {
    <#
    .SYNOPSIS
    Processes a complete poll result and saves new notifications locally.
    .DESCRIPTION
    Unexpected preview advisories are warned about but not forwarded. A broken
    event is logged without preventing later valid events from being saved.
    Any such errors still fail the cycle so monitoring does not hide partial work.
    .OUTPUTS
    The number of newly saved records when the cycle has no processing errors.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable[]]$Events,
        [Parameter(Mandatory)][hashtable]$Identity,
        [Parameter(Mandatory)][string]$StateDirectory,
        [int]$MaxSpoolFiles = 10000,
        [long]$MaxSpoolBytes = 104857600
    )
    $advisories = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $failures = 0
    $saved = 0
    foreach ($event in $Events) {
        try {
            if ($event['EventStatus'] -eq 'Advisory' -and $event['EventType'] -eq 'SpotRebalanceRecommendation') {
                if ([string]::IsNullOrWhiteSpace($event['EventId'])) { throw 'Scheduled event is missing EventId.' }
                # Avoid one warning every second for the same advisory. The cache
                # is refreshed per poll and is intentionally not an event archive.
                if ($advisories.Add([string]$event.EventId) -and -not $script:ReportedAdvisoryIds.Contains([string]$event.EventId)) {
                    Write-CollectorLog -StateDirectory $StateDirectory -Component Collect -Level Warning -Message "Ignored preview SpotRebalanceRecommendation advisory $($event.EventId). This collector uses only the GA 2020-07-01 API; no preview feature was enabled."
                }
                continue
            }
            $notification = New-VmNotification -Event $event -Identity $Identity
            if ($notification -and (Save-VmNotification -Notification $notification -StateDirectory $StateDirectory -MaxSpoolFiles $MaxSpoolFiles -MaxSpoolBytes $MaxSpoolBytes)) {
                $saved++
            }
        }
        catch {
            $failures++
            Write-CollectorLog -StateDirectory $StateDirectory -Component Collect -Message $_.Exception.Message
        }
    }
    # Retain only advisories still present, keeping the warning cache bounded.
    $script:ReportedAdvisoryIds = $advisories
    if ($failures -gt 0) { throw "$failures scheduled event(s) could not be processed. Other valid events were processed; inspect collector errors." }
    $saved
}

function Write-AtomicJson {
    <#
    .SYNOPSIS
    Replaces a JSON file using a temporary file in the same directory.
    .DESCRIPTION
    Readers normally see the previous complete file or the replacement, not a
    half-written document. This reduces partial-write risk, but is not a backup
    or a guarantee against filesystem, disk or host failure.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Value)
    $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [System.IO.File]::WriteAllText($temporary, ($Value | ConvertTo-Json -Depth 15 -Compress), [System.Text.UTF8Encoding]::new($false))
        [System.IO.File]::Move($temporary, $Path, $true)
    }
    finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force }
    }
}

function Read-SpoolRecord {
    <#
    .SYNOPSIS
    Loads and checks one local Pending/Sent notification record.
    .DESCRIPTION
    The filename must match its notification ID. Corrupt records deliberately
    raise an error and stay on disk: preserve and investigate them rather than
    deleting warnings or silently skipping a possible delivery problem.
    #>
    param([Parameter(Mandatory)][string]$Path)
    try { $record = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable }
    catch { throw "Cannot read spool record '$Path'. Preserve it and investigate disk health or JSON corruption." }
    if ($record.state -notin @('Pending', 'Sent') -or -not $record.notification -or
        $record.notification.notificationId -notmatch '^[a-f0-9]{64}$' -or
        [System.IO.Path]::GetFileNameWithoutExtension($Path) -cne $record.notification.notificationId) {
        throw "Invalid spool record '$Path'."
    }
    $record
}

function Save-VmNotification {
    <#
    .SYNOPSIS
    Saves a notification once, before any network delivery is attempted.
    .DESCRIPTION
    Pending files hold work to send. Sent files remain as duplicate-suppression
    markers. Capacity includes both, and reaching a limit raises an error rather
    than deleting undelivered work.
    .OUTPUTS
    True for a newly saved record; false for an existing, valid notification ID.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Notification,
        [Parameter(Mandatory)][string]$StateDirectory,
        [int]$MaxSpoolFiles = 10000,
        [long]$MaxSpoolBytes = 104857600
    )
    $path = Join-Path $StateDirectory "$($Notification.notificationId).json"
    if (Test-Path -LiteralPath $path) {
        $null = Read-SpoolRecord $path
        return $false
    }
    $files = @(Get-ChildItem -LiteralPath $StateDirectory -Filter '*.json' -File)
    $bytes = 0L
    foreach ($file in $files) { $bytes += $file.Length }
    # Reserve conservative room for a new record before writing. These limits
    # do not guarantee that the disk has space or that a later write will succeed.
    if ($files.Count -ge $MaxSpoolFiles -or ($bytes + 65536) -gt $MaxSpoolBytes) {
        throw 'Local spool capacity reached. New warnings cannot be persisted. Restore delivery or increase capacity; pending events were not deleted.'
    }
    Write-AtomicJson -Path $path -Value @{
        state = 'Pending'; notification = $Notification
        attempts = 0; nextAttemptUtc = [datetimeoffset]::UtcNow.ToString('o'); sentUtc = $null
    }
    $true
}

function Get-ServiceBusToken {
    <#
    .SYNOPSIS
    Gets a short-lived Service Bus token using the VM's system-assigned identity.
    .DESCRIPTION
    Reuses the in-memory token until it approaches expiry. A token proves the
    identity was authenticated, not that it has permission to send to this queue.
    Never print the returned token or add it to spool records.
    #>
    if ($script:Token -and $script:TokenExpires -gt [datetimeoffset]::UtcNow.AddMinutes(5)) { return $script:Token }
    $response = Invoke-CollectorHttp -Uri 'http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https%3A%2F%2Fservicebus.azure.net%2F' -Metadata -Headers @{ Metadata = 'true' }
    $token = ConvertFrom-ResponseJson $response
    if (-not $token.access_token -or -not $token.expires_on) { throw 'Managed identity response is missing access_token or expires_on.' }
    $script:Token = [string]$token.access_token
    $script:TokenExpires = [datetimeoffset]::FromUnixTimeSeconds([long]$token.expires_on)
    $script:Token
}

function Get-DeliveryRetrySeconds {
    <#
    .SYNOPSIS
    Chooses how long a failed notification should wait before another attempt.
    .DESCRIPTION
    Temporary failures use increasing delays plus small random jitter to reduce
    synchronized retries across VMs. Retry-After can extend that wait. Other HTTP
    errors wait 15 minutes so operators can repair identity/configuration issues.
    .OUTPUTS
    The delay in seconds; no sleeping or retry happens inside this function.
    #>
    param([int]$Attempts, [System.Exception]$Exception)
    $status = $Exception.Data['StatusCode']
    if ($status -and [int]$status -notin @(408, 429, 500, 502, 503, 504)) {
        # Auth/configuration failures are not hot-retried; keep the warning for repair.
        return 900
    }
    $backoff = [math]::Min(300, [math]::Pow(2, [math]::Min($Attempts, 8))) + (Get-Random -Minimum 0 -Maximum 5)
    $hint = [string]$Exception.Data['RetryAfter']
    $seconds = 0
    if ([int]::TryParse($hint, [ref]$seconds) -and $seconds -gt 0) {
        return [int][math]::Max($backoff, $seconds)
    }
    $date = [datetimeoffset]::MinValue
    if ($hint -and [datetimeoffset]::TryParse($hint, [ref]$date)) {
        return [int][math]::Max($backoff, [math]::Ceiling(($date - [datetimeoffset]::UtcNow).TotalSeconds))
    }
    [int]$backoff
}

function Send-SpoolBatch {
    <#
    .SYNOPSIS
    Sends a bounded batch of due Pending records to Service Bus over HTTPS.
    .DESCRIPTION
    HTTP 201 means the queue accepted the message, not that email or ServiceNow
    completed. Failures leave the record Pending with a persisted retry time.
    A valid response is required before writing a Sent marker.
    .OUTPUTS
    Count of accepted messages whose Sent state was saved during this batch.
    Failures are also written to the dispatcher log and Windows Event Log.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$StateDirectory,
        [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z][a-zA-Z0-9-]{4,48}[a-zA-Z0-9]$')][string]$ServiceBusNamespace,
        [Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]{0,49}$')][string]$QueueName,
        [ValidateRange(1, 1000)][int]$BatchSize = 20
    )
    $sent = 0
    $considered = 0
    foreach ($file in (Get-ChildItem -LiteralPath $StateDirectory -Filter '*.json' -File | Sort-Object LastWriteTimeUtc)) {
        $record = Read-SpoolRecord $file.FullName
        # A sleeping/restarted dispatcher reads its retry schedule from disk,
        # so restarting it does not immediately resend every failed message.
        if ($record.state -eq 'Sent' -or [datetimeoffset]$record.nextAttemptUtc -gt [datetimeoffset]::UtcNow) { continue }
        if ($considered -ge $BatchSize) { break }
        $considered++
        try {
            $token = Get-ServiceBusToken
            $headers = @{
                Authorization = "Bearer $token"
                # Stable MessageId is what Service Bus uses for its configured
                # duplicate-detection window; do not generate a GUID per retry.
                BrokerProperties = (@{ MessageId = $record.notification.notificationId; ContentType = 'application/json' } | ConvertTo-Json -Compress)
            }
            $body = $record.notification | ConvertTo-Json -Depth 10 -Compress
            $response = Invoke-CollectorHttp -Uri "https://$ServiceBusNamespace.servicebus.windows.net/$QueueName/messages" -Method POST -Headers $headers -Body $body
            if ([int]$response.StatusCode -ne 201) { throw 'Service Bus send did not return HTTP 201; retain the notification.' }
        }
        catch {
            # A rejected token is discarded so the next scheduled attempt can
            # request a fresh one. Other failures do not expose token contents.
            if ($_.Exception.Data['StatusCode'] -eq 401) { $script:Token = $null }
            $record.attempts = [int]$record.attempts + 1
            $delay = Get-DeliveryRetrySeconds -Attempts $record.attempts -Exception $_.Exception
            $record.nextAttemptUtc = [datetimeoffset]::UtcNow.AddSeconds($delay).ToString('o')
            Write-AtomicJson -Path $file.FullName -Value $record
            Write-CollectorLog -StateDirectory $StateDirectory -Component Dispatch -Level Warning -Message "Notification $($record.notification.notificationId) remains pending. $($_.Exception.Message) Next attempt in $delay seconds."
            # Avoid a tight burst when the endpoint, identity, or network is unavailable.
            break
        }
        # A crash here can cause a repeat send. Stable MessageId and the cloud ledger
        # reduce duplicates; neither can make an external email exactly-once.
        $record.state = 'Sent'
        $record.sentUtc = [datetimeoffset]::UtcNow.ToString('o')
        Write-AtomicJson -Path $file.FullName -Value $record
        $sent++
    }
    $sent
}

function Remove-OldSentRecords {
    <#
    .SYNOPSIS
    Removes expired local duplicate markers, never Pending notifications.
    .DESCRIPTION
    The dispatcher runs this maintenance approximately hourly. Sent means queue
    acceptance only; removing a local marker does not delete anything in Azure.
    #>
    param([Parameter(Mandatory)][string]$StateDirectory, [int]$RetentionDays = 14)
    foreach ($file in (Get-ChildItem -LiteralPath $StateDirectory -Filter '*.json' -File)) {
        $record = Read-SpoolRecord $file.FullName
        if ($record.state -eq 'Sent' -and [datetimeoffset]$record.sentUtc -lt [datetimeoffset]::UtcNow.AddDays(-$RetentionDays)) {
            Remove-Item -LiteralPath $file.FullName -Force
        }
    }
}

function Write-CollectorLog {
    <#
    .SYNOPSIS
    Records operator-visible messages without depending on central connectivity.
    .DESCRIPTION
    Writes a UTC local log and stderr, plus Windows Application event 4101 when
    available. Log rotation retains one previous copy. Pass sanitized messages,
    never HTTP authorization headers, tokens or passwords.
    #>
    param([Parameter(Mandatory)][string]$StateDirectory, [Parameter(Mandatory)][string]$Message, [ValidateSet('Error','Warning','Information')][string]$Level = 'Error', [string]$Component = 'Collector')
    $log = Join-Path $StateDirectory "$Component.log"
    if ((Test-Path -LiteralPath $log) -and (Get-Item -LiteralPath $log).Length -gt 5242880) {
        Move-Item -LiteralPath $log -Destination "$log.1" -Force
    }
    Add-Content -LiteralPath $log -Value "$([datetimeoffset]::UtcNow.ToString('o')) [$Level] $Message" -Encoding utf8
    [Console]::Error.WriteLine("[$Level] $Message")
    if ($IsWindows) {
        # Installation registers this source. Failure to log must remain visible.
        try {
            [System.Diagnostics.EventLog]::WriteEntry('AzureVmDisruptionCollector', $Message,
                [System.Diagnostics.EventLogEntryType]::$Level, 4101)
        }
        catch { [Console]::Error.WriteLine("Windows Event Log write failed: $($_.Exception.GetType().Name). See $log.") }
    }
}

Export-ModuleMember -Function *
