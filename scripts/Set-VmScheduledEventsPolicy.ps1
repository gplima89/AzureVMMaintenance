#Requires -Version 7.4

<#
.SYNOPSIS
Opts Azure VMs in to (or out of) Scheduled Events delivery to Event Grid and
Azure Resource Graph. PREVIEW feature: not recommended for production.
.DESCRIPTION
Sets only properties.scheduledEventsPolicy.scheduledEventsAdditionalPublishingTargets
.eventGridAndResourceGraph on each selected standalone VM, keeping any other
scheduledEventsPolicy settings. Nothing is installed inside the guest OS.

Targets are discovered with Azure Resource Graph (complete skip-token paging),
then each VM is read, patched (Compute API 2025-04-01 or newer) and read again
to confirm. VMs in a scale set or availability set are reported and skipped:
Azure requires the policy on the set itself, the same for every member.

Requires Azure CLI signed in (used only to obtain an ARM access token; tokens are
never printed) and, for opt-in, the SendScheduledEventsPolicy (Microsoft.Compute)
and ScheduledEventsActivity (Microsoft.Maintenance) preview features Registered
in every target subscription. Needs Microsoft.Compute/virtualMachines/read and
write on the target VMs (for example, Virtual Machine Contributor).

Results are written to a new timestamped folder under the current directory
(or -OutputPath): results.csv, results.jsonl and summary.json. Treat them as
confidential: they contain resource names and IDs.
.PARAMETER ResourceId
One or more VM resource IDs.
.PARAMETER ResourceGroupName
Every VM in this resource group (in each -SubscriptionId).
.PARAMETER TagName
Every VM that has this tag (any value unless -TagValue is given). Tag names are
compared case-insensitively, like Azure does.
.PARAMETER TagValue
Optional tag value to match (case-insensitive).
.PARAMETER SubscriptionId
Subscriptions to search for -ResourceGroupName or -TagName. Defaults to the
Azure CLI's current subscription. Must all be in the same tenant.
.PARAMETER Disable
Opts the VMs out (rollback). Sets eventGridAndResourceGraph.enable to false.
.PARAMETER CheckOnly
Runs the prerequisite checks only and exits. Makes read-only Azure calls and a
temporary write probe in the output folder's parent (deleted immediately).
.PARAMETER ThrottleLimit
Maximum VMs updated in parallel (1-32). ARM and Compute throttle writes per
subscription; the script honors Retry-After, so a higher value is not always faster.
.PARAMETER OutputPath
Parent folder for the results folder. Defaults to the current directory.
.PARAMETER ApiVersion
Compute API version used to read and patch VMs. Must be 2025-04-01 or newer.
.EXAMPLE
.\Set-VmScheduledEventsPolicy.ps1 -ResourceGroupName rg-app01 -CheckOnly
Checks Azure CLI sign-in, subscription state, preview features and API support.
.EXAMPLE
.\Set-VmScheduledEventsPolicy.ps1 -ResourceGroupName rg-app01 -WhatIf
Lists what would change (reads each VM; writes nothing to Azure).
.EXAMPLE
.\Set-VmScheduledEventsPolicy.ps1 -TagName scheduledEventsPreview -TagValue true -SubscriptionId 00000000-0000-0000-0000-000000000000 -Confirm:$false
Opts in every tagged VM in that subscription without prompting.
.EXAMPLE
.\Set-VmScheduledEventsPolicy.ps1 -ResourceGroupName rg-app01 -Disable
Rollback: opts the VMs out again.
.NOTES
Changing this property updates the VM model only. See docs/11-Preview-EventGrid.md.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High', DefaultParameterSetName = 'ByResourceGroup')]
param(
    [Parameter(Mandatory, ParameterSetName = 'ById')]
    [ValidatePattern('^/subscriptions/[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}/resourceGroups/[-\w.()]{1,90}/providers/Microsoft\.Compute/virtualMachines/[-\w.]{1,64}$')]
    [string[]]$ResourceId,

    [Parameter(Mandatory, ParameterSetName = 'ByResourceGroup')]
    [ValidatePattern('^[-\w.()]{1,90}$')]
    [string]$ResourceGroupName,

    [Parameter(Mandatory, ParameterSetName = 'ByTag')]
    [ValidatePattern('^[^<>%&\\?/\p{Cc}]{1,512}$')]
    [string]$TagName,

    [Parameter(ParameterSetName = 'ByTag')]
    [ValidatePattern('^[^\p{Cc}]{0,256}$')]
    [string]$TagValue,

    [Parameter(ParameterSetName = 'ByResourceGroup')]
    [Parameter(ParameterSetName = 'ByTag')]
    [ValidatePattern('^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$')]
    [string[]]$SubscriptionId,

    [switch]$Disable,
    [switch]$CheckOnly,
    [ValidateRange(1, 32)][int]$ThrottleLimit = 8,
    [string]$OutputPath,
    [ValidatePattern('^\d{4}-\d{2}-\d{2}(-preview)?$')][string]$ApiVersion = '2025-04-01'
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Arm = 'https://management.azure.com'
$ArgApiVersion = '2022-10-01'
$BatchSize = 500
$Desired = -not $Disable.IsPresent
$Features = @(
    @{ Namespace = 'Microsoft.Compute'; Name = 'SendScheduledEventsPolicy' }
    @{ Namespace = 'Microsoft.Maintenance'; Name = 'ScheduledEventsActivity' }
)

# Shared by the main runspace and the parallel workers (functions do not cross
# runspace boundaries, so they are defined once as text and loaded in both).
$SharedFunctions = @'
function Get-RetryDelayMilliseconds {
    param([int]$Attempt, $RetryAfter)
    $jitter = Get-Random -Minimum 0 -Maximum 1000
    $value = if ($RetryAfter) { [string]@($RetryAfter)[0] } else { $null }
    $seconds = 0
    if ($value -and [int]::TryParse($value, [ref]$seconds)) { return [Math]::Min($seconds, 300) * 1000 + $jitter }
    $date = [datetimeoffset]::MinValue
    if ($value -and [datetimeoffset]::TryParse($value, [ref]$date)) {
        return [int][Math]::Clamp(($date - [datetimeoffset]::UtcNow).TotalMilliseconds, 0, 300000) + $jitter
    }
    [int]([Math]::Min([Math]::Pow(2, $Attempt), 60) * 1000) + $jitter
}

# Calls ARM with bounded retries. Retries throttling (429), conflicts from an
# operation already in progress (409), timeouts and 5xx; never auth/validation.
function Invoke-Arm {
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PATCH')][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][securestring]$Token,
        $Body,
        [int]$MaxAttempts = 6
    )
    for ($attempt = 1; ; $attempt++) {
        $request = @{
            Method = $Method; Uri = $Uri; Authentication = 'Bearer'; Token = $Token
            SkipHttpErrorCheck = $true; StatusCodeVariable = 'status'; ResponseHeadersVariable = 'headers'
            TimeoutSec = 100
        }
        if ($null -ne $Body) { $request.Body = $Body | ConvertTo-Json -Depth 20 -Compress; $request.ContentType = 'application/json' }
        $status = 0; $headers = @{}
        try { $response = Invoke-RestMethod @request }
        catch {
            $transient = $_.Exception -is [System.Net.Http.HttpRequestException] -or $_.Exception -is [System.Threading.Tasks.TaskCanceledException] -or $_.Exception -is [System.IO.IOException]
            if (-not $transient -or $attempt -ge $MaxAttempts) { throw "Error calling $Method $($Uri.Split('?')[0]): $($_.Exception.Message)" }
            Start-Sleep -Milliseconds (Get-RetryDelayMilliseconds -Attempt $attempt)
            continue
        }
        if ($status -ge 200 -and $status -lt 300) {
            return [pscustomobject]@{ Status = $status; Body = $response; Headers = $headers }
        }
        if ($status -notin 408, 409, 429, 500, 502, 503, 504 -or $attempt -ge $MaxAttempts) {
            $code = try { $response.error.code } catch { $null }
            $message = try { $response.error.message } catch { $null }
            throw "HTTP $status from $Method $($Uri.Split('?')[0]): $code $message".Trim()
        }
        Start-Sleep -Milliseconds (Get-RetryDelayMilliseconds -Attempt $attempt -RetryAfter $headers['Retry-After'])
    }
}

function Get-PublishingEnabled($Policy) {
    if ($null -eq $Policy) { return $null }
    $targets = $Policy.PSObject.Properties['scheduledEventsAdditionalPublishingTargets']
    if (-not $targets -or $null -eq $targets.Value) { return $null }
    $target = $targets.Value.PSObject.Properties['eventGridAndResourceGraph']
    if (-not $target -or $null -eq $target.Value) { return $null }
    $enable = $target.Value.PSObject.Properties['enable']
    if (-not $enable) { return $null }
    [bool]$enable.Value
}

function Set-VmPublishing {
    param($Vm, [bool]$Desired, [bool]$Apply, [string]$ApiVersion, [securestring]$Token)
    $result = [ordered]@{
        TimestampUtc = [datetime]::UtcNow.ToString('o'); SubscriptionId = $Vm.subscriptionId
        ResourceGroup = $Vm.resourceGroup; VmName = $Vm.name; Before = ''; After = ''
        Status = ''; Detail = ''; ResourceId = $Vm.id
    }
    try {
        if ($Vm.vmssId) {
            $result.Status = 'Skipped'
            $result.Detail = "Scale set member. Set scheduledEventsPolicy on the scale set: $($Vm.vmssId)"
            return [pscustomobject]$result
        }
        if ($Vm.availabilitySetId) {
            $result.Status = 'Skipped'
            $result.Detail = "Availability set member. Set scheduledEventsPolicy on the availability set: $($Vm.availabilitySetId)"
            return [pscustomobject]$result
        }
        $uri = "https://management.azure.com$($Vm.id)?api-version=$ApiVersion"
        $current = (Invoke-Arm -Method GET -Uri $uri -Token $Token).Body
        $policyProperty = $current.properties.PSObject.Properties['scheduledEventsPolicy']
        $policy = if ($policyProperty -and $null -ne $policyProperty.Value) { $policyProperty.Value } else { [pscustomobject]@{} }
        $before = Get-PublishingEnabled $policy
        $result.Before = if ($null -eq $before) { 'NotSet' } else { "$before" }
        if ($before -eq $Desired -or (-not $Desired -and $null -eq $before)) {
            $result.After = $result.Before
            $result.Status = if ($Desired) { 'AlreadyEnabled' } else { 'AlreadyDisabled' }
            return [pscustomobject]$result
        }
        if (-not $Apply) {
            $result.Status = if ($Desired) { 'WouldEnable' } else { 'WouldDisable' }
            return [pscustomobject]$result
        }
        # Keep every other scheduledEventsPolicy setting; replace only this target.
        $targets = $policy.PSObject.Properties['scheduledEventsAdditionalPublishingTargets']
        if (-not $targets -or $null -eq $targets.Value) {
            $policy | Add-Member -NotePropertyName scheduledEventsAdditionalPublishingTargets -NotePropertyValue ([pscustomobject]@{}) -Force
        }
        $policy.scheduledEventsAdditionalPublishingTargets | Add-Member -NotePropertyName eventGridAndResourceGraph -Force -NotePropertyValue ([pscustomobject]@{
                enable = $Desired; scheduledEventsApiVersion = '2020-07-01'
            })
        $patch = Invoke-Arm -Method PATCH -Uri $uri -Token $Token -Body @{ properties = @{ scheduledEventsPolicy = $policy } }
        $operation = @($patch.Headers['Azure-AsyncOperation'])[0]
        if ($operation) {
            $deadline = [datetime]::UtcNow.AddMinutes(10)
            do {
                Start-Sleep -Seconds 5
                $state = (Invoke-Arm -Method GET -Uri $operation -Token $Token).Body.status
            } while ($state -notin 'Succeeded', 'Failed', 'Canceled' -and [datetime]::UtcNow -lt $deadline)
            if ($state -ne 'Succeeded') { throw "The VM update ended with status '$state'." }
        }
        $after = Get-PublishingEnabled (Invoke-Arm -Method GET -Uri $uri -Token $Token).Body.properties.scheduledEventsPolicy
        $result.After = if ($null -eq $after) { 'NotSet' } else { "$after" }
        if ($after -eq $Desired) {
            $result.Status = if ($Desired) { 'Enabled' } else { 'Disabled' }
        }
        else {
            $result.Status = 'Failed'
            $result.Detail = 'The update finished but the VM does not report the requested value.'
        }
    }
    catch {
        $result.Status = 'Failed'
        $result.Detail = $_.Exception.Message
    }
    [pscustomobject]$result
}
'@
. ([scriptblock]::Create($SharedFunctions))

function Write-Check([string]$Name, [bool]$Passed, [string]$Detail) {
    $label = if ($Passed) { '[OK]  ' } else { '[FAIL]' }
    $color = if ($Passed) { 'Green' } else { 'Red' }
    Write-Host ("  {0} {1}{2}" -f $label, $Name, $(if ($Detail) { ": $Detail" } else { '' })) -ForegroundColor $color
}

function Get-ArmToken([string]$Subscription) {
    $json = az account get-access-token --resource "$Arm/" --subscription $Subscription -o json 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $json) { throw 'Azure CLI could not get an ARM token. Run az login (and az account set) and try again.' }
    $raw = $json | ConvertFrom-Json
    $expires = if ($raw.PSObject.Properties['expires_on']) { [datetimeoffset]::FromUnixTimeSeconds([long]$raw.expires_on) } else { [datetimeoffset]::Parse($raw.expiresOn) }
    [pscustomobject]@{ Token = (ConvertTo-SecureString -String $raw.accessToken -AsPlainText -Force); ExpiresOn = $expires.ToUniversalTime() }
}

function ConvertTo-KqlLiteral([string]$Value) {
    "'" + ($Value -replace '\\', '\\' -replace "'", "\'") + "'"
}

# Pages Azure Resource Graph with the skip token until it is absent and rejects
# inconsistent pages instead of returning a partial result as success.
function Invoke-ArgQuery {
    param([string[]]$Subscriptions, [string]$Query, [securestring]$Token)
    $countQuery = "$Query | summarize Total = count()"
    $expected = [long]((Invoke-Arm -Method POST -Uri "$Arm/providers/Microsoft.ResourceGraph/resources?api-version=$ArgApiVersion" -Token $Token -Body @{
                subscriptions = $Subscriptions; query = $countQuery; options = @{ resultFormat = 'objectArray' }
            }).Body.data[0].Total)
    $rows = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $tokens = [System.Collections.Generic.HashSet[string]]::new()
    $skipToken = $null; $pages = 0
    do {
        $options = @{ '$top' = 1000; resultFormat = 'objectArray' }
        if ($skipToken) { $options['$skipToken'] = $skipToken }
        $page = (Invoke-Arm -Method POST -Uri "$Arm/providers/Microsoft.ResourceGraph/resources?api-version=$ArgApiVersion" -Token $Token -Body @{
                subscriptions = $Subscriptions; query = "$Query | order by id asc"; options = $options
            }).Body
        $pages++
        $data = @($page.data)
        $next = if ($page.PSObject.Properties['$skipToken']) { $page.'$skipToken' } else { $null }
        if ($data.Count -eq 0 -and $next) { throw 'Resource Graph returned an empty page with a continuation token.' }
        if ($page.resultTruncated -eq 'true' -and -not $next) { throw 'Resource Graph truncated the results without a continuation token.' }
        if ($next -and -not $tokens.Add($next)) { throw 'Resource Graph repeated a continuation token.' }
        foreach ($row in $data) {
            if (-not $seen.Add($row.id)) { throw "Resource Graph returned a duplicate ID: $($row.id)" }
            $rows.Add($row)
        }
        $skipToken = $next
    } while ($skipToken)
    if ($rows.Count -ne $expected) {
        Write-Warning "Resource Graph count changed during discovery (expected $expected, received $($rows.Count)). Resources may have changed; rerun in a stable window if this matters."
    }
    [pscustomobject]@{ Rows = $rows; Expected = $expected; Pages = $pages }
}

function Protect-CsvValue($Value) {
    $text = [string]$Value
    if ($text -match '^[=+\-@\t\r]') { $text = "'" + $text }
    '"' + ($text -replace '"', '""') + '"'
}

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
$action = if ($Desired) { 'Opt in to Scheduled Events delivery to Event Grid and Resource Graph (PREVIEW)' } else { 'Opt out of Scheduled Events delivery to Event Grid and Resource Graph (rollback)' }
Write-Host "Preflight checks ($action)" -ForegroundColor Cyan
if (-not (Get-Command az -ErrorAction SilentlyContinue)) { Write-Check 'Azure CLI' $false 'az is not on PATH. Install Azure CLI.'; exit 2 }
$account = az account show -o json 2>$null | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or -not $account) { Write-Check 'Azure CLI sign-in' $false 'Run az login, then az account set --subscription <id>.'; exit 2 }
Write-Check 'Azure CLI sign-in' $true "tenant $($account.tenantId)"

$targetSubscriptions = @(if ($PSCmdlet.ParameterSetName -eq 'ById') {
        $ResourceId | ForEach-Object { $_.Split('/')[2].ToLowerInvariant() } | Sort-Object -Unique
    }
    elseif ($SubscriptionId) { $SubscriptionId | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique }
    else { $account.id.ToLowerInvariant() })

$armToken = Get-ArmToken -Subscription $targetSubscriptions[0]
Write-Check 'ARM access token' $true "valid until $($armToken.ExpiresOn.ToString('u'))"

$failed = $false
foreach ($sub in $targetSubscriptions) {
    try {
        $info = (Invoke-Arm -Method GET -Uri "$Arm/subscriptions/$sub`?api-version=2022-12-01" -Token $armToken.Token).Body
        if ($info.tenantId -and $info.tenantId -ne $account.tenantId) { throw "is in tenant $($info.tenantId), not the signed-in tenant; run once per tenant" }
        Write-Check "Subscription $sub" ($info.state -eq 'Enabled') "state $($info.state)"
        if ($info.state -ne 'Enabled') { $failed = $true }
    }
    catch { Write-Check "Subscription $sub" $false $_.Exception.Message; $failed = $true; continue }

    foreach ($feature in $Features) {
        try {
            $state = (Invoke-Arm -Method GET -Token $armToken.Token -Uri "$Arm/subscriptions/$sub/providers/Microsoft.Features/providers/$($feature.Namespace)/features/$($feature.Name)?api-version=2021-07-01").Body.properties.state
        }
        catch { $state = "unknown ($($_.Exception.Message))" }
        $ok = $state -eq 'Registered'
        if ($ok -or $Desired) { Write-Check "  Preview feature $($feature.Namespace)/$($feature.Name)" $ok $state }
        else { Write-Host "  [WARN] Preview feature $($feature.Namespace)/$($feature.Name): $state (opt-out may still work)" -ForegroundColor Yellow }
        if (-not $ok -and $Desired) {
            Write-Host "         Fix: az feature register --namespace $($feature.Namespace) --name $($feature.Name) --subscription $sub; then az provider register -n $($feature.Namespace)" -ForegroundColor Yellow
            $failed = $true
        }
    }

    try {
        $types = (Invoke-Arm -Method GET -Token $armToken.Token -Uri "$Arm/subscriptions/$sub/providers/Microsoft.Compute?api-version=2021-04-01").Body.resourceTypes
        $versions = @(($types | Where-Object resourceType -eq 'virtualMachines').apiVersions)
        $supported = $versions -contains $ApiVersion -and $ApiVersion -ge '2025-04-01'
        Write-Check "  Compute API $ApiVersion" $supported $(if ($supported) { 'supported' } else { 'not available or older than 2025-04-01' })
        if (-not $supported) { $failed = $true }
    }
    catch { Write-Check "  Compute API $ApiVersion" $false $_.Exception.Message; $failed = $true }
}

try {
    $null = Invoke-Arm -Method POST -Uri "$Arm/providers/Microsoft.ResourceGraph/resources?api-version=$ArgApiVersion" -Token $armToken.Token -Body @{
        subscriptions = $targetSubscriptions; query = 'resources | take 1 | project id'; options = @{ resultFormat = 'objectArray' }
    }
    Write-Check 'Azure Resource Graph query' $true
}
catch { Write-Check 'Azure Resource Graph query' $false $_.Exception.Message; $failed = $true }

$outputParent = if ($OutputPath) { $OutputPath } else { $PWD.Path }
try {
    if (-not (Test-Path -LiteralPath $outputParent -PathType Container)) { throw "folder '$outputParent' does not exist" }
    $probe = Join-Path $outputParent ".write-probe-$([guid]::NewGuid().ToString('N'))"
    try { [System.IO.File]::WriteAllText($probe, 'probe') } finally { Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
    Write-Check 'Output folder writable' $true $outputParent
}
catch { Write-Check 'Output folder writable' $false $_.Exception.Message; $failed = $true }

if ($failed) { Write-Host 'Preflight failed. Nothing was changed.' -ForegroundColor Red; exit 2 }
if ($CheckOnly) { Write-Host 'Preflight passed. -CheckOnly: nothing was discovered or changed.' -ForegroundColor Green; return }

# ---------------------------------------------------------------------------
# Discovery
# ---------------------------------------------------------------------------
$projection = '| project id, name, resourceGroup, subscriptionId, vmssId = tostring(properties.virtualMachineScaleSet.id), availabilitySetId = tostring(properties.availabilitySet.id)'
$baseQuery = "resources | where type =~ 'microsoft.compute/virtualmachines'"
$discovered = [System.Collections.Generic.List[object]]::new()
$notFound = [System.Collections.Generic.List[string]]::new()
$expectedTotal = 0L; $pageTotal = 0
switch ($PSCmdlet.ParameterSetName) {
    'ById' {
        $ids = @($ResourceId | Sort-Object -Unique -Culture ([cultureinfo]::InvariantCulture))
        for ($i = 0; $i -lt $ids.Count; $i += 200) {
            $batch = @($ids[$i..([Math]::Min($i + 199, $ids.Count - 1))])
            $list = ($batch | ForEach-Object { ConvertTo-KqlLiteral $_ }) -join ', '
            $subs = @($batch | ForEach-Object { $_.Split('/')[2].ToLowerInvariant() } | Sort-Object -Unique)
            $page = Invoke-ArgQuery -Subscriptions $subs -Token $armToken.Token -Query "$baseQuery | where id in~ ($list) $projection"
            $pageTotal += $page.Pages; $expectedTotal += $batch.Count
            $found = [System.Collections.Generic.HashSet[string]]::new([string[]]@($page.Rows | ForEach-Object { $_.id }), [StringComparer]::OrdinalIgnoreCase)
            $page.Rows | ForEach-Object { $discovered.Add($_) }
            $batch | Where-Object { -not $found.Contains($_) } | ForEach-Object { $notFound.Add($_) }
        }
    }
    'ByResourceGroup' {
        $page = Invoke-ArgQuery -Subscriptions $targetSubscriptions -Token $armToken.Token -Query "$baseQuery | where resourceGroup =~ $(ConvertTo-KqlLiteral $ResourceGroupName) $projection"
        $page.Rows | ForEach-Object { $discovered.Add($_) }; $expectedTotal = $page.Expected; $pageTotal = $page.Pages
    }
    'ByTag' {
        $valueFilter = if ($PSBoundParameters.ContainsKey('TagValue')) { " and tostring(tag[1]) =~ $(ConvertTo-KqlLiteral $TagValue)" } else { '' }
        $query = "$baseQuery | mv-expand bagexpansion=array tag = tags | where tostring(tag[0]) =~ $(ConvertTo-KqlLiteral $TagName)$valueFilter $projection"
        $page = Invoke-ArgQuery -Subscriptions $targetSubscriptions -Token $armToken.Token -Query $query
        $page.Rows | ForEach-Object { $discovered.Add($_) }; $expectedTotal = $page.Expected; $pageTotal = $page.Pages
    }
}
Write-Host ("Discovered {0} VM(s) in {1} Resource Graph page(s){2}." -f $discovered.Count, $pageTotal, $(if ($notFound.Count) { "; $($notFound.Count) requested ID(s) not found" } else { '' })) -ForegroundColor Cyan
if ($discovered.Count -eq 0 -and $notFound.Count -eq 0) { Write-Host 'No VMs matched. Nothing to do.'; return }

$apply = $false
if ($discovered.Count -gt 0) {
    if ($PSCmdlet.ShouldProcess("$($discovered.Count) virtual machine(s)", $action)) { $apply = $true }
    elseif (-not $WhatIfPreference) { Write-Host 'Cancelled. Nothing was changed.' -ForegroundColor Yellow; return }
}

# ---------------------------------------------------------------------------
# Update and report
# ---------------------------------------------------------------------------
$runFolder = Join-Path $outputParent ('vm-scheduled-events-policy-' + [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss'))
while (Test-Path -LiteralPath $runFolder) { $runFolder += '-1' }
$null = New-Item -ItemType Directory -Path $runFolder -WhatIf:$false -Confirm:$false
$columns = 'TimestampUtc', 'SubscriptionId', 'ResourceGroup', 'VmName', 'Before', 'After', 'Status', 'Detail', 'ResourceId'
$csv = [System.IO.StreamWriter]::new((Join-Path $runFolder 'results.csv'), $false, [System.Text.UTF8Encoding]::new($true))
$jsonl = [System.IO.StreamWriter]::new((Join-Path $runFolder 'results.jsonl'), $false, [System.Text.UTF8Encoding]::new($false))
$counts = @{}
$runStatus = 'Failed'
try {
    $csv.WriteLine(($columns | ForEach-Object { Protect-CsvValue $_ }) -join ',')
    $write = {
        param($Row)
        $csv.WriteLine(($columns | ForEach-Object { Protect-CsvValue $Row.$_ }) -join ',')
        $jsonl.WriteLine(($Row | ConvertTo-Json -Compress))
        $counts[$Row.Status] = 1 + [int]$counts[$Row.Status]
    }
    foreach ($id in $notFound) {
        & $write ([pscustomobject][ordered]@{
                TimestampUtc = [datetime]::UtcNow.ToString('o'); SubscriptionId = $id.Split('/')[2]; ResourceGroup = $id.Split('/')[4]
                VmName = $id.Split('/')[-1]; Before = ''; After = ''; Status = 'NotFound'
                Detail = 'Not found by Resource Graph (deleted, no read access, or not yet indexed).'; ResourceId = $id
            })
    }
    $processed = 0
    for ($i = 0; $i -lt $discovered.Count; $i += $BatchSize) {
        if ($armToken.ExpiresOn -lt [datetimeoffset]::UtcNow.AddMinutes(15)) { $armToken = Get-ArmToken -Subscription $targetSubscriptions[0] }
        $batch = $discovered.GetRange($i, [Math]::Min($BatchSize, $discovered.Count - $i))
        $token = $armToken.Token
        $batch | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
            . ([scriptblock]::Create($using:SharedFunctions))
            Set-VmPublishing -Vm $_ -Desired $using:Desired -Apply $using:apply -ApiVersion $using:ApiVersion -Token $using:token
        } | ForEach-Object {
            & $write $_
            $processed++
            Write-Progress -Activity $action -Status "$processed of $($discovered.Count)" -PercentComplete ([int](100 * $processed / $discovered.Count))
        }
        $csv.Flush(); $jsonl.Flush()
    }
    Write-Progress -Activity $action -Completed
    $runStatus = if ($counts['Failed']) { 'Partial' } elseif (-not $apply) { 'WhatIf' } else { 'Completed' }
}
finally {
    $csv.Dispose(); $jsonl.Dispose()
    [ordered]@{
        RunStatus = $runStatus; Action = $action; Applied = $apply; ApiVersion = $ApiVersion
        Scope = $PSCmdlet.ParameterSetName; Subscriptions = $targetSubscriptions
        ResourceGraphPages = $pageTotal; ResourceGraphExpected = $expectedTotal; Discovered = $discovered.Count
        NotFound = $notFound.Count; StatusCounts = $counts; FinishedUtc = [datetime]::UtcNow.ToString('o')
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $runFolder 'summary.json') -Encoding utf8 -WhatIf:$false -Confirm:$false
}

Write-Host ''
Write-Host "Run status: $runStatus" -ForegroundColor $(if ($runStatus -in 'Completed', 'WhatIf') { 'Green' } else { 'Yellow' })
$counts.GetEnumerator() | Sort-Object Name | ForEach-Object { Write-Host ("  {0,-16} {1}" -f $_.Name, $_.Value) }
Write-Host "Results: $runFolder"
if ($counts['Skipped']) { Write-Host 'Skipped VMs belong to a scale set or availability set; set scheduledEventsPolicy on the set itself (see docs/11-Preview-EventGrid.md).' -ForegroundColor Yellow }
if ($runStatus -eq 'Partial') { exit 1 }
