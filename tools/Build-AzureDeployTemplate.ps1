#Requires -Version 7.4

<#
.SYNOPSIS
Generates deploy/azuredeploy.json, the ARM template behind the Deploy to Azure button.
.DESCRIPTION
Maintainer tool. End users do NOT run this; they click the README button.

The Logic App workflow is rendered by the same Terraform module the Terraform
deployment uses (terraform/modules/workflow_definition), so both deployment
options run an identical workflow. Steps:

1. Render the four workflow variants (checkpoints on/off x ServiceNow on/off)
   twice with Terraform: once with unique placeholder tokens, once with
   realistic sample values. No Azure connection or provider is used.
2. Replace each placeholder with the matching ARM template expression.
3. Self-check: evaluate those ARM expressions with the sample values and
   require an exact match with Terraform's sample rendering.
4. Write the template, or with -Check, fail if the committed file is stale.

Run after changing anything under terraform/modules/workflow_definition, then
commit the regenerated template together with the module change.
.PARAMETER Check
Verifies that the committed template is current. Writes nothing.
.EXAMPLE
pwsh -NoProfile -File .\tools\Build-AzureDeployTemplate.ps1
.EXAMPLE
pwsh -NoProfile -File .\tools\Build-AzureDeployTemplate.ps1 -Check
#>
[CmdletBinding()]
param([switch]$Check)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$moduleDirectory = Join-Path $repoRoot 'terraform\modules\workflow_definition'
$outputPath = Join-Path $repoRoot 'deploy\azuredeploy.json'
if (-not (Get-Command terraform -ErrorAction SilentlyContinue)) { throw 'Terraform must be on PATH to render the shared workflow module.' }

# Each placeholder maps to the ARM expression that supplies the real value.
# Placeholders are plain uppercase text so templatefile/jsonencode keep them intact.
$placeholders = [ordered]@{
    QQARMQUEUEURLQQ    = "variables('queueUrl')"
    QQARMLEDGERURLQQ   = "variables('checkpointTableUrl')"
    QQARMIDENTITYIDQQ  = "variables('workflowIdentityId')"
    QQARMOPSEMAILQQ    = "parameters('operationsEmail')"
    QQARMSNURLQQ       = "variables('serviceNowInstanceUrl')"
    QQARMSNUSERQQ      = "parameters('serviceNowUsername')"
    QQARMSNSECRETURIQQ = "variables('serviceNowPasswordSecretUri')"
    QQARMSNGROUPQQ     = "parameters('serviceNowAssignmentGroupSysId')"
}
$intervalPlaceholder = 987654321
$intervalExpression = "parameters('pollIntervalMinutes')"

# Realistic values used only for the offline equivalence check. The username
# contains an apostrophe to prove ARM string quoting is escaped correctly.
$sample = @{
    "variables('queueUrl')"                        = 'https://sample-namespace.servicebus.windows.net/vm-disruptions'
    "variables('checkpointTableUrl')"              = 'https://samplecheckpoints.table.core.windows.net/notificationcheckpoints'
    "variables('workflowIdentityId')"              = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-sample/providers/Microsoft.ManagedIdentity/userAssignedIdentities/sample-workflow'
    "parameters('operationsEmail')"                = 'ops@example.com'
    "variables('serviceNowInstanceUrl')"           = 'https://example.service-now.com'
    "parameters('serviceNowUsername')"             = "o'brien.integration"
    "variables('serviceNowPasswordSecretUri')"     = 'https://examplevault.vault.azure.net/secrets/servicenow-password'
    "parameters('serviceNowAssignmentGroupSysId')" = '0123456789abcdef0123456789abcdef'
    "parameters('pollIntervalMinutes')"            = 3
}

$variants = [ordered]@{
    workflowEmail                 = @{ checkpoints = $false; serviceNow = $false }
    workflowEmailCheckpoints      = @{ checkpoints = $true; serviceNow = $false }
    workflowServiceNow            = @{ checkpoints = $false; serviceNow = $true }
    workflowServiceNowCheckpoints = @{ checkpoints = $true; serviceNow = $true }
}

function ConvertTo-HclString([string]$Value) { $Value | ConvertTo-Json -Compress }

function New-ModuleBlock {
    param([string]$Name, [hashtable]$Variant, [hashtable]$Values, $Interval)
    $ledger = if ($Variant.checkpoints) { ConvertTo-HclString $Values.ledger } else { 'null' }
    $serviceNow = 'null'
    if ($Variant.serviceNow) {
        $serviceNow = "{`n    instance_url = $(ConvertTo-HclString $Values.snUrl)`n    username = $(ConvertTo-HclString $Values.snUser)`n    password_secret_uri = $(ConvertTo-HclString $Values.snSecret)`n    assignment_group_sys_id = $(ConvertTo-HclString $Values.snGroup)`n  }"
    }
    @"
module "$Name" {
  source                = "./module"
  queue_url             = $(ConvertTo-HclString $Values.queue)
  ledger_url            = $ledger
  enable_checkpoints    = $($Variant.checkpoints.ToString().ToLowerInvariant())
  identity_id           = $(ConvertTo-HclString $Values.identity)
  operations_email      = $(ConvertTo-HclString $Values.email)
  poll_interval_minutes = $Interval
  servicenow            = $serviceNow
}
output "$Name" { value = jsonencode(module.$Name.definition) }

"@
}

function Invoke-WorkflowRender {
    # Renders every variant twice inside a disposable folder. Terraform needs no
    # provider or credentials because the module only evaluates templates.
    $work = Join-Path ([IO.Path]::GetTempPath()) "vmd-armgen-$([guid]::NewGuid().ToString('N'))"
    $null = New-Item -ItemType Directory -Path (Join-Path $work 'module')
    try {
        Copy-Item -Path (Join-Path $moduleDirectory '*') -Destination (Join-Path $work 'module')
        $tokenValues = @{
            queue = 'QQARMQUEUEURLQQ'; ledger = 'QQARMLEDGERURLQQ'; identity = 'QQARMIDENTITYIDQQ'; email = 'QQARMOPSEMAILQQ'
            snUrl = 'QQARMSNURLQQ'; snUser = 'QQARMSNUSERQQ'; snSecret = 'QQARMSNSECRETURIQQ'; snGroup = 'QQARMSNGROUPQQ'
        }
        $sampleValues = @{
            queue = $sample["variables('queueUrl')"]; ledger = $sample["variables('checkpointTableUrl')"]
            identity = $sample["variables('workflowIdentityId')"]; email = $sample["parameters('operationsEmail')"]
            snUrl = $sample["variables('serviceNowInstanceUrl')"]; snUser = $sample["parameters('serviceNowUsername')"]
            snSecret = $sample["variables('serviceNowPasswordSecretUri')"]; snGroup = $sample["parameters('serviceNowAssignmentGroupSysId')"]
        }
        $config = [Text.StringBuilder]::new()
        foreach ($name in $variants.Keys) {
            $null = $config.Append((New-ModuleBlock -Name "${name}_arm" -Variant $variants[$name] -Values $tokenValues -Interval $intervalPlaceholder))
            $null = $config.Append((New-ModuleBlock -Name "${name}_sample" -Variant $variants[$name] -Values $sampleValues -Interval $sample[$intervalExpression]))
        }
        [IO.File]::WriteAllText((Join-Path $work 'main.tf'), $config.ToString())
        foreach ($arguments in @(@('init', '-input=false', '-no-color'), @('apply', '-auto-approve', '-input=false', '-no-color'))) {
            $log = & terraform "-chdir=$work" @arguments 2>&1
            if ($LASTEXITCODE -ne 0) { throw "terraform $($arguments[0]) failed:`n$($log -join "`n")" }
        }
        $raw = & terraform "-chdir=$work" output -json
        if ($LASTEXITCODE -ne 0) { throw 'Reading rendered workflow definitions failed.' }
        $outputs = ($raw -join "`n") | ConvertFrom-Json -AsHashtable -Depth 200
        $rendered = @{}
        foreach ($key in $outputs.Keys) { $rendered[$key] = $outputs[$key].value | ConvertFrom-Json -AsHashtable -Depth 200 }
        $rendered
    }
    finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

$tokenPattern = ($placeholders.Keys | ForEach-Object { [regex]::Escape($_) }) -join '|'

function ConvertTo-ArmString([string]$Text) {
    # Strings containing placeholders become [concat(...)] expressions; other
    # strings that begin with '[' are escaped so ARM treats them as literals.
    if ($Text -notmatch $tokenPattern) {
        if ($Text.StartsWith('[')) { return "[$Text" }
        return $Text
    }
    if ($placeholders.Contains($Text)) { return "[$($placeholders[$Text])]" }
    $parts = [Collections.Generic.List[string]]::new()
    foreach ($piece in [regex]::Split($Text, "($tokenPattern)")) {
        if ($piece -eq '') { continue }
        if ($placeholders.Contains($piece)) { $parts.Add($placeholders[$piece]) }
        else { $parts.Add("'" + $piece.Replace("'", "''") + "'") }
    }
    "[concat($($parts -join ', '))]"
}

function ConvertTo-ArmValue($Node) {
    if ($null -eq $Node) { return $null }
    if ($Node -is [Collections.IDictionary]) {
        $copy = [ordered]@{}
        foreach ($key in $Node.Keys) { $copy[$key] = ConvertTo-ArmValue $Node[$key] }
        return $copy
    }
    if ($Node -is [string]) { return ConvertTo-ArmString $Node }
    if ($Node -is [Collections.IList]) {
        $items = [object[]]::new($Node.Count)
        for ($i = 0; $i -lt $Node.Count; $i++) { $items[$i] = ConvertTo-ArmValue $Node[$i] }
        Write-Output -NoEnumerate $items
        return
    }
    if (($Node -is [int] -or $Node -is [long]) -and $Node -eq $intervalPlaceholder) { return "[$intervalExpression]" }
    $Node
}

function Resolve-ArmExpression([string]$Text) {
    # Minimal evaluator for exactly the expression forms this generator emits.
    if ($Text.StartsWith('[[')) { return $Text.Substring(1) }
    if (-not ($Text.StartsWith('[') -and $Text.EndsWith(']'))) { return $Text }
    $body = $Text.Substring(1, $Text.Length - 2)
    if ($sample.Contains($body)) { return $sample[$body] }
    if (-not ($body.StartsWith('concat(') -and $body.EndsWith(')'))) { throw "Unexpected ARM expression: $Text" }
    $inner = $body.Substring(7, $body.Length - 8)
    $result = [Text.StringBuilder]::new()
    $position = 0
    while ($position -lt $inner.Length) {
        if ($inner[$position] -eq ',' -or $inner[$position] -eq ' ') { $position++; continue }
        if ($inner[$position] -eq "'") {
            $position++
            while ($true) {
                if ($inner[$position] -eq "'") {
                    if ($position + 1 -lt $inner.Length -and $inner[$position + 1] -eq "'") { $null = $result.Append("'"); $position += 2; continue }
                    $position++; break
                }
                $null = $result.Append($inner[$position]); $position++
            }
            continue
        }
        $match = [regex]::Match($inner.Substring($position), "^(?:variables|parameters)\('[A-Za-z]+'\)")
        if (-not $match.Success) { throw "Unexpected token in: $Text" }
        $null = $result.Append([string]$sample[$match.Value])
        $position += $match.Length
    }
    $result.ToString()
}

function Resolve-ArmValue($Node) {
    if ($null -eq $Node) { return $null }
    if ($Node -is [Collections.IDictionary]) {
        $copy = [ordered]@{}
        foreach ($key in $Node.Keys) { $copy[$key] = Resolve-ArmValue $Node[$key] }
        return $copy
    }
    if ($Node -is [string]) { return Resolve-ArmExpression $Node }
    if ($Node -is [Collections.IList]) {
        $items = [object[]]::new($Node.Count)
        for ($i = 0; $i -lt $Node.Count; $i++) { $items[$i] = Resolve-ArmValue $Node[$i] }
        Write-Output -NoEnumerate $items
        return
    }
    $Node
}

function Get-SortedNode($Value) {
    # Sorted keys make the comparison independent of property order.
    if ($Value -is [Collections.IDictionary]) {
        $sorted = [ordered]@{}
        foreach ($key in ($Value.Keys | Sort-Object -CaseSensitive)) { $sorted[$key] = Get-SortedNode $Value[$key] }
        return $sorted
    }
    if ($Value -is [Collections.IList] -and $Value -isnot [string]) {
        $items = [object[]]::new($Value.Count)
        for ($i = 0; $i -lt $Value.Count; $i++) { $items[$i] = Get-SortedNode $Value[$i] }
        Write-Output -NoEnumerate $items
        return
    }
    $Value
}

function ConvertTo-CanonicalJson($Node) { (Get-SortedNode $Node) | ConvertTo-Json -Depth 100 -Compress }

$rendered = Invoke-WorkflowRender
$workflowVariables = [ordered]@{}
foreach ($name in $variants.Keys) {
    $armVariant = ConvertTo-ArmValue $rendered["${name}_arm"]
    $evaluated = ConvertTo-CanonicalJson (Resolve-ArmValue $armVariant)
    $expected = ConvertTo-CanonicalJson $rendered["${name}_sample"]
    if ($evaluated -cne $expected) { throw "ARM workflow variant '$name' does not match the Terraform rendering. Do not publish." }
    $workflowVariables[$name] = $armVariant
}

$roles = [ordered]@{
    serviceBusDataSender   = '69a216fc-b8fb-44d8-bc22-1f3c2cd27a39'
    serviceBusDataReceiver = '4f6d3b9b-027b-4f4c-9142-0e5a2a2247e0'
    tableDataContributor   = '0a9a7e1f-b9d0-4cc4-a60d-0319b160aaa3'
    keyVaultSecretsUser    = '4633458b-17de-408a-b874-0445c86b69e6'
}

function New-Parameter([string]$Type, $Default, [string]$Description, [hashtable]$Extra = @{}) {
    $parameter = [ordered]@{ type = $Type }
    if ($null -ne $Default) { $parameter.defaultValue = $Default }
    foreach ($key in ($Extra.Keys | Sort-Object)) { $parameter[$key] = $Extra[$key] }
    $parameter.metadata = [ordered]@{ description = $Description }
    $parameter
}

# The portal form lists parameters in this order, most important first.
$parameters = [ordered]@{
    location                       = New-Parameter 'string' '[resourceGroup().location]' 'Azure region for the central resources. Defaults to the selected resource group''s region.'
    namePrefix                     = New-Parameter 'string' 'vmdisruption' 'Short prefix for resource names: 3-20 lowercase letters, digits or hyphens, starting with a letter. Example: vmnotice.' @{ minLength = 3; maxLength = 20 }
    operationsEmail                = New-Parameter 'string' $null 'REQUIRED. One mailbox or distribution-group address that receives VM disruption emails and infrastructure alerts.' @{ minLength = 6 }
    enableCheckpoints              = New-Parameter 'bool' $false 'false (recommended to start): no extra Storage account; retries can send duplicate emails or tickets. true: adds a small Table Storage account that reduces duplicates. It uses a public endpoint with Microsoft Entra authentication only; some organizations'' Azure Policy blocks this.'
    vmSenderPrincipalIds           = New-Parameter 'array' ([object[]]@()) 'Optional. VM system-assigned identity Object (principal) IDs allowed to send, as a JSON list, e.g. ["<first VM object ID>", "<second VM object ID>"]. Leave [] to grant VMs later from the queue''s Access control (IAM) page.'
    senderGroupPrincipalId         = New-Parameter 'string' '' 'Optional. Object ID of an existing Microsoft Entra security group containing VM identities that may send. Preferred for many VMs.'
    enableWorkflow                 = New-Parameter 'bool' $false 'Leave false for the first deployment. Authorize the Outlook connection, then select Enable on the Logic App. When redeploying later, set this to match the Logic App''s current state.'
    enableServiceHealthAlert       = New-Parameter 'bool' $true 'Email Azure Service Health notices for THIS subscription only. Other subscriptions need their own alert.'
    serviceNowInstanceUrl          = New-Parameter 'string' '' 'Optional. ServiceNow instance URL, e.g. https://yourinstance.service-now.com. Leave blank for email only. When set, the ServiceNow username, Key Vault resource ID and secret name are required.'
    serviceNowUsername             = New-Parameter 'string' '' 'ServiceNow integration account username. Required only when a ServiceNow instance URL is set.'
    serviceNowKeyVaultResourceId   = New-Parameter 'string' '' 'Resource ID of an existing Key Vault that uses Azure RBAC permissions and stores the ServiceNow password, e.g. /subscriptions/.../resourceGroups/.../providers/Microsoft.KeyVault/vaults/name. The workflow identity receives Key Vault Secrets User on this vault.'
    serviceNowPasswordSecretName   = New-Parameter 'string' '' 'Name of the Key Vault secret holding the ServiceNow password. The password itself is never entered in this form.'
    serviceNowAssignmentGroupSysId = New-Parameter 'string' '' 'Optional 32-character ServiceNow assignment group sys_id.'
    serviceBusNamespaceName        = New-Parameter 'string' '' 'Advanced. Leave blank to generate a globally unique name.'
    queueName                      = New-Parameter 'string' 'vm-disruptions' 'Advanced. Queue name that VM collectors send to.' @{ minLength = 1; maxLength = 50 }
    checkpointStorageAccountName   = New-Parameter 'string' '' 'Advanced. Used only when checkpoints are enabled. Leave blank to generate a globally unique name.'
    pollIntervalMinutes            = New-Parameter 'int' 1 'Advanced. How often the Logic App checks the queue, in minutes (1-15). Higher values reduce cost but delay warnings.' @{ minValue = 1; maxValue = 15 }
    backlogAlertThreshold          = New-Parameter 'int' 100 'Advanced. Alert when more than this many messages wait in the queue.' @{ minValue = 1 }
    tags                           = New-Parameter 'object' ([ordered]@{ purpose = 'vm-disruption-notifications' }) 'Tags applied to the created resources.'
}

$variables = [ordered]@{
    serviceBusNamespaceName      = "[if(empty(parameters('serviceBusNamespaceName')), format('{0}-{1}', toLower(parameters('namePrefix')), uniqueString(resourceGroup().id)), parameters('serviceBusNamespaceName'))]"
    checkpointStorageAccountName = "[if(empty(parameters('checkpointStorageAccountName')), concat('vmdcp', uniqueString(resourceGroup().id)), parameters('checkpointStorageAccountName'))]"
    identityName                 = "[format('{0}-workflow', parameters('namePrefix'))]"
    connectionName               = "[format('{0}-outlook', parameters('namePrefix'))]"
    workflowName                 = "[format('{0}-notify', parameters('namePrefix'))]"
    actionGroupName              = "[format('{0}-operations', parameters('namePrefix'))]"
    keyVaultDeploymentName       = "[format('{0}-keyvault-access', parameters('namePrefix'))]"
    queueUrl                     = "[format('https://{0}.servicebus.windows.net/{1}', variables('serviceBusNamespaceName'), parameters('queueName'))]"
    checkpointTableUrl           = "[format('https://{0}.table.core.windows.net/notificationcheckpoints', variables('checkpointStorageAccountName'))]"
    queueResourceId              = "[resourceId('Microsoft.ServiceBus/namespaces/queues', variables('serviceBusNamespaceName'), parameters('queueName'))]"
    storageAccountId             = "[resourceId('Microsoft.Storage/storageAccounts', variables('checkpointStorageAccountName'))]"
    workflowIdentityId           = "[resourceId('Microsoft.ManagedIdentity/userAssignedIdentities', variables('identityName'))]"
    workflowResourceId           = "[resourceId('Microsoft.Logic/workflows', variables('workflowName'))]"
    actionGroupId                = "[resourceId('Microsoft.Insights/actionGroups', variables('actionGroupName'))]"
    office365ApiId               = "[subscriptionResourceId('Microsoft.Web/locations/managedApis', parameters('location'), 'office365')]"
    serviceNowEnabled            = "[not(empty(trim(parameters('serviceNowInstanceUrl'))))]"
    serviceNowInstanceUrl        = "[if(endsWith(trim(parameters('serviceNowInstanceUrl')), '/'), take(trim(parameters('serviceNowInstanceUrl')), max(0, sub(length(trim(parameters('serviceNowInstanceUrl'))), 1))), trim(parameters('serviceNowInstanceUrl')))]"
    # A harmless placeholder ID keeps split() valid when ServiceNow is not used.
    keyVaultIdParts              = "[split(if(empty(parameters('serviceNowKeyVaultResourceId')), format('{0}/providers/Microsoft.KeyVault/vaults/unused', resourceGroup().id), parameters('serviceNowKeyVaultResourceId')), '/')]"
    serviceNowPasswordSecretUri  = "[format('https://{0}.vault.azure.net/secrets/{1}', variables('keyVaultIdParts')[8], parameters('serviceNowPasswordSecretName'))]"
}
foreach ($role in $roles.Keys) { $variables["${role}RoleId"] = "[subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '$($roles[$role])')]" }
foreach ($name in $workflowVariables.Keys) { $variables[$name] = $workflowVariables[$name] }

$identityPrincipal = "[reference(variables('workflowIdentityId'), '2023-01-31').principalId]"
$queueScope = "[format('Microsoft.ServiceBus/namespaces/{0}/queues/{1}', variables('serviceBusNamespaceName'), parameters('queueName'))]"
$tableScope = "[format('Microsoft.Storage/storageAccounts/{0}/tableServices/default/tables/notificationcheckpoints', variables('checkpointStorageAccountName'))]"
$receiverAssignmentName = "[guid(variables('queueResourceId'), variables('workflowIdentityId'), variables('serviceBusDataReceiverRoleId'))]"
$ledgerAssignmentName = "[guid(variables('storageAccountId'), variables('workflowIdentityId'), variables('tableDataContributorRoleId'))]"

function New-MetricCriterion([string]$Name, [string]$Namespace, [string]$Metric, [string]$Aggregation, $Threshold, [switch]$QueueDimension) {
    $criterion = [ordered]@{
        name = $Name; criterionType = 'StaticThresholdCriterion'; metricNamespace = $Namespace; metricName = $Metric
        operator = 'GreaterThan'; threshold = $Threshold; timeAggregation = $Aggregation
    }
    if ($QueueDimension) { $criterion.dimensions = @(, [ordered]@{ name = 'EntityName'; operator = 'Include'; values = @(, "[parameters('queueName')]") }) }
    $criterion
}

function New-MetricAlert([string]$Suffix, [string]$Description, [string]$Scope, $Criterion, [string[]]$DependsOn) {
    $properties = [ordered]@{}
    if ($Description) { $properties.description = $Description }
    $properties.severity = 2
    $properties.enabled = $true
    $properties.scopes = @(, $Scope)
    $properties.evaluationFrequency = 'PT1M'
    $properties.windowSize = 'PT5M'
    $properties.autoMitigate = $true
    $properties.criteria = [ordered]@{ 'odata.type' = 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'; allOf = @(, $Criterion) }
    $properties.actions = @(, [ordered]@{ actionGroupId = "[variables('actionGroupId')]" })
    [ordered]@{
        type = 'Microsoft.Insights/metricAlerts'; apiVersion = '2018-03-01'
        name = "[format('{0}-$Suffix', parameters('namePrefix'))]"; location = 'global'; tags = "[parameters('tags')]"
        dependsOn = $DependsOn
        properties = $properties
    }
}

$namespaceId = "[resourceId('Microsoft.ServiceBus/namespaces', variables('serviceBusNamespaceName'))]"
$resources = @(
    [ordered]@{
        type = 'Microsoft.ManagedIdentity/userAssignedIdentities'; apiVersion = '2023-01-31'
        name = "[variables('identityName')]"; location = "[parameters('location')]"; tags = "[parameters('tags')]"
    },
    [ordered]@{
        type = 'Microsoft.ServiceBus/namespaces'; apiVersion = '2024-01-01'
        name = "[variables('serviceBusNamespaceName')]"; location = "[parameters('location')]"; tags = "[parameters('tags')]"
        sku = [ordered]@{ name = 'Standard'; tier = 'Standard' }
        properties = [ordered]@{ minimumTlsVersion = '1.2'; disableLocalAuth = $true; publicNetworkAccess = 'Enabled' }
    },
    [ordered]@{
        type = 'Microsoft.ServiceBus/namespaces/queues'; apiVersion = '2024-01-01'
        name = "[format('{0}/{1}', variables('serviceBusNamespaceName'), parameters('queueName'))]"
        dependsOn = @(, $namespaceId)
        properties = [ordered]@{
            lockDuration = 'PT5M'; maxSizeInMegabytes = 5120; requiresDuplicateDetection = $true
            duplicateDetectionHistoryTimeWindow = 'P7D'; defaultMessageTimeToLive = 'P7D'
            deadLetteringOnMessageExpiration = $true; maxDeliveryCount = 10; enablePartitioning = $false
        }
    },
    [ordered]@{
        type = 'Microsoft.Authorization/roleAssignments'; apiVersion = '2022-04-01'; scope = $queueScope
        name = $receiverAssignmentName
        dependsOn = @("[variables('queueResourceId')]", "[variables('workflowIdentityId')]")
        properties = [ordered]@{ roleDefinitionId = "[variables('serviceBusDataReceiverRoleId')]"; principalId = $identityPrincipal; principalType = 'ServicePrincipal' }
    },
    [ordered]@{
        type = 'Microsoft.Authorization/roleAssignments'; apiVersion = '2022-04-01'; scope = $queueScope
        name = "[guid(variables('queueResourceId'), parameters('vmSenderPrincipalIds')[copyIndex()], variables('serviceBusDataSenderRoleId'))]"
        copy = [ordered]@{ name = 'vmSenders'; count = "[length(parameters('vmSenderPrincipalIds'))]" }
        dependsOn = @(, "[variables('queueResourceId')]")
        properties = [ordered]@{ roleDefinitionId = "[variables('serviceBusDataSenderRoleId')]"; principalId = "[parameters('vmSenderPrincipalIds')[copyIndex()]]"; principalType = 'ServicePrincipal' }
    },
    [ordered]@{
        condition = "[not(empty(parameters('senderGroupPrincipalId')))]"
        type = 'Microsoft.Authorization/roleAssignments'; apiVersion = '2022-04-01'; scope = $queueScope
        name = "[guid(variables('queueResourceId'), parameters('senderGroupPrincipalId'), variables('serviceBusDataSenderRoleId'))]"
        dependsOn = @(, "[variables('queueResourceId')]")
        properties = [ordered]@{ roleDefinitionId = "[variables('serviceBusDataSenderRoleId')]"; principalId = "[parameters('senderGroupPrincipalId')]"; principalType = 'Group' }
    },
    [ordered]@{
        condition = "[parameters('enableCheckpoints')]"
        type = 'Microsoft.Storage/storageAccounts'; apiVersion = '2024-01-01'
        name = "[variables('checkpointStorageAccountName')]"; location = "[parameters('location')]"; tags = "[parameters('tags')]"
        kind = 'StorageV2'; sku = [ordered]@{ name = 'Standard_LRS' }
        properties = [ordered]@{
            minimumTlsVersion = 'TLS1_2'; supportsHttpsTrafficOnly = $true; allowSharedKeyAccess = $false
            defaultToOAuthAuthentication = $true; allowBlobPublicAccess = $false; publicNetworkAccess = 'Enabled'
        }
    },
    [ordered]@{
        condition = "[parameters('enableCheckpoints')]"
        type = 'Microsoft.Storage/storageAccounts/tableServices/tables'; apiVersion = '2024-01-01'
        name = "[format('{0}/default/notificationcheckpoints', variables('checkpointStorageAccountName'))]"
        dependsOn = @(, "[variables('storageAccountId')]")
    },
    [ordered]@{
        condition = "[parameters('enableCheckpoints')]"
        type = 'Microsoft.Authorization/roleAssignments'; apiVersion = '2022-04-01'; scope = $tableScope
        name = $ledgerAssignmentName
        dependsOn = @("[resourceId('Microsoft.Storage/storageAccounts/tableServices/tables', variables('checkpointStorageAccountName'), 'default', 'notificationcheckpoints')]", "[variables('workflowIdentityId')]")
        properties = [ordered]@{ roleDefinitionId = "[variables('tableDataContributorRoleId')]"; principalId = $identityPrincipal; principalType = 'ServicePrincipal' }
    },
    [ordered]@{
        # The Key Vault may be in another resource group or subscription, so
        # its role assignment is made by a nested deployment scoped to it.
        condition = "[variables('serviceNowEnabled')]"
        type = 'Microsoft.Resources/deployments'; apiVersion = '2025-04-01'
        name = "[variables('keyVaultDeploymentName')]"
        subscriptionId = "[variables('keyVaultIdParts')[2]]"; resourceGroup = "[variables('keyVaultIdParts')[4]]"
        dependsOn = @(, "[variables('workflowIdentityId')]")
        properties = [ordered]@{
            mode = 'Incremental'; expressionEvaluationOptions = [ordered]@{ scope = 'inner' }
            parameters = [ordered]@{
                vaultName = [ordered]@{ value = "[variables('keyVaultIdParts')[8]]" }
                principalId = [ordered]@{ value = $identityPrincipal }
                roleDefinitionId = [ordered]@{ value = "[variables('keyVaultSecretsUserRoleId')]" }
            }
            template = [ordered]@{
                '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#'
                contentVersion = '1.0.0.0'
                parameters = [ordered]@{ vaultName = [ordered]@{ type = 'string' }; principalId = [ordered]@{ type = 'string' }; roleDefinitionId = [ordered]@{ type = 'string' } }
                resources = @(, [ordered]@{
                    type = 'Microsoft.Authorization/roleAssignments'; apiVersion = '2022-04-01'
                    scope = "[format('Microsoft.KeyVault/vaults/{0}', parameters('vaultName'))]"
                    name = "[guid(resourceId('Microsoft.KeyVault/vaults', parameters('vaultName')), parameters('principalId'), parameters('roleDefinitionId'))]"
                    properties = [ordered]@{ roleDefinitionId = "[parameters('roleDefinitionId')]"; principalId = "[parameters('principalId')]"; principalType = 'ServicePrincipal' }
                })
            }
        }
    },
    [ordered]@{
        type = 'Microsoft.Web/connections'; apiVersion = '2016-06-01'
        name = "[variables('connectionName')]"; location = "[parameters('location')]"; tags = "[parameters('tags')]"
        properties = [ordered]@{ displayName = 'VM disruption operations email'; api = [ordered]@{ id = "[variables('office365ApiId')]" } }
    },
    [ordered]@{
        type = 'Microsoft.Logic/workflows'; apiVersion = '2019-05-01'
        name = "[variables('workflowName')]"; location = "[parameters('location')]"; tags = "[parameters('tags')]"
        # Wait for every permission the workflow needs. ARM drops dependencies
        # on resources whose condition is false.
        dependsOn = @(
            "[variables('workflowIdentityId')]",
            "[resourceId('Microsoft.Web/connections', variables('connectionName'))]",
            "[extensionResourceId(variables('queueResourceId'), 'Microsoft.Authorization/roleAssignments', $($receiverAssignmentName.Trim('[', ']')))]",
            "[extensionResourceId(resourceId('Microsoft.Storage/storageAccounts/tableServices/tables', variables('checkpointStorageAccountName'), 'default', 'notificationcheckpoints'), 'Microsoft.Authorization/roleAssignments', $($ledgerAssignmentName.Trim('[', ']')))]",
            "[variables('keyVaultDeploymentName')]"
        )
        identity = [ordered]@{ type = 'UserAssigned'; userAssignedIdentities = [ordered]@{ "[variables('workflowIdentityId')]" = [ordered]@{} } }
        properties = [ordered]@{
            state = "[if(parameters('enableWorkflow'), 'Enabled', 'Disabled')]"
            definition = "[if(parameters('enableCheckpoints'), if(variables('serviceNowEnabled'), variables('workflowServiceNowCheckpoints'), variables('workflowEmailCheckpoints')), if(variables('serviceNowEnabled'), variables('workflowServiceNow'), variables('workflowEmail')))]"
            parameters = [ordered]@{
                '$connections' = [ordered]@{
                    value = [ordered]@{
                        office365 = [ordered]@{
                            id = "[variables('office365ApiId')]"
                            connectionId = "[resourceId('Microsoft.Web/connections', variables('connectionName'))]"
                            connectionName = "[variables('connectionName')]"
                        }
                    }
                }
            }
        }
    },
    [ordered]@{
        type = 'Microsoft.Insights/actionGroups'; apiVersion = '2023-01-01'
        name = "[variables('actionGroupName')]"; location = 'Global'; tags = "[parameters('tags')]"
        properties = [ordered]@{
            groupShortName = 'VmOps'; enabled = $true
            emailReceivers = @(, [ordered]@{ name = 'operations'; emailAddress = "[parameters('operationsEmail')]"; useCommonAlertSchema = $true })
        }
    },
    (New-MetricAlert 'deadletters' 'Messages require investigation in the dead-letter queue. They are NOT automatically replayed.' $namespaceId `
        (New-MetricCriterion 'DeadLetters' 'Microsoft.ServiceBus/namespaces' 'DeadletteredMessages' 'Average' 0 -QueueDimension) `
        @("[variables('queueResourceId')]", "[variables('actionGroupId')]")),
    (New-MetricAlert 'backlog' 'Notification backlog is growing. Depth does not prove message age or timely delivery.' $namespaceId `
        (New-MetricCriterion 'ActiveMessages' 'Microsoft.ServiceBus/namespaces' 'ActiveMessages' 'Average' "[parameters('backlogAlertThreshold')]" -QueueDimension) `
        @("[variables('queueResourceId')]", "[variables('actionGroupId')]")),
    (New-MetricAlert 'workflow-failures' '' "[variables('workflowResourceId')]" `
        (New-MetricCriterion 'RunsFailed' 'Microsoft.Logic/workflows' 'RunsFailed' 'Total' 0) `
        @("[variables('workflowResourceId')]", "[variables('actionGroupId')]")),
    [ordered]@{
        condition = "[parameters('enableServiceHealthAlert')]"
        type = 'Microsoft.Insights/activityLogAlerts'; apiVersion = '2020-10-01'
        name = "[format('{0}-service-health', parameters('namePrefix'))]"; location = 'Global'; tags = "[parameters('tags')]"
        dependsOn = @(, "[variables('actionGroupId')]")
        properties = [ordered]@{
            enabled = $true; description = 'Service Health notifications in this subscription, directly to operations email.'
            scopes = @(, "[subscription().id]")
            condition = [ordered]@{ allOf = @(, [ordered]@{ field = 'category'; equals = 'ServiceHealth' }) }
            actions = [ordered]@{ actionGroups = @(, [ordered]@{ actionGroupId = "[variables('actionGroupId')]" }) }
        }
    }
)

$outputs = [ordered]@{
    serviceBusNamespace         = [ordered]@{ type = 'string'; value = "[variables('serviceBusNamespaceName')]" }
    queueName                   = [ordered]@{ type = 'string'; value = "[parameters('queueName')]" }
    queueResourceId             = [ordered]@{ type = 'string'; value = "[variables('queueResourceId')]" }
    collectorInstallCommand     = [ordered]@{ type = 'string'; value = "[format('.\Install-VmDisruptionMonitor.ps1 -ServiceBusNamespace {0} -QueueName {1} -Start', variables('serviceBusNamespaceName'), parameters('queueName'))]" }
    workflowIdentityPrincipalId = [ordered]@{ type = 'string'; value = $identityPrincipal }
    logicAppPortalUrl           = [ordered]@{ type = 'string'; value = "[format('https://portal.azure.com/#resource{0}/overview', variables('workflowResourceId'))]" }
    outlookConnectionPortalUrl  = [ordered]@{ type = 'string'; value = "[format('https://portal.azure.com/#resource{0}/edit', resourceId('Microsoft.Web/connections', variables('connectionName')))]" }
    checkpointTableUrl          = [ordered]@{ type = 'string'; value = "[if(parameters('enableCheckpoints'), variables('checkpointTableUrl'), '')]" }
    serviceNowEnabled           = [ordered]@{ type = 'bool'; value = "[variables('serviceNowEnabled')]" }
}

$template = [ordered]@{
    '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#'
    contentVersion = '1.0.0.0'
    metadata       = [ordered]@{
        description = 'Central resources for Azure VM disruption notifications. GENERATED by tools/Build-AzureDeployTemplate.ps1 from terraform/modules/workflow_definition; do not edit by hand.'
    }
    parameters     = $parameters
    variables      = $variables
    resources      = $resources
    outputs        = $outputs
}

$json = ($template | ConvertTo-Json -Depth 100) -replace "`r`n", "`n"
$json += "`n"

# Guard rails on the final document, not just the workflow fragments.
foreach ($token in $placeholders.Keys) { if ($json.Contains($token)) { throw "Unreplaced placeholder $token in template." } }
if ($json.Contains([string]$intervalPlaceholder)) { throw 'Unreplaced interval placeholder in template.' }
if ($json -match '"pattern(?:Properties)?"\s*:') { throw 'Logic Apps Parse JSON rejects regex schema keywords; template must not contain them.' }
$longest = ([regex]::Matches($json, '"\[(?:[^"\\]|\\.)*\]"') | ForEach-Object Length | Measure-Object -Maximum).Maximum
if ($longest -gt 20000) { throw "An ARM expression is $longest characters; ARM limits expressions to 24,576." }
$null = $json | ConvertFrom-Json -Depth 200

if ($Check) {
    if (-not (Test-Path -LiteralPath $outputPath)) { throw "Missing $outputPath. Run this script without -Check." }
    $existing = [IO.File]::ReadAllText($outputPath) -replace "`r`n", "`n"
    if ($existing -cne $json) { throw 'deploy/azuredeploy.json is out of date with the Terraform workflow module. Run tools/Build-AzureDeployTemplate.ps1 and commit the result.' }
    'deploy/azuredeploy.json is current. All 4 workflow variants match the Terraform rendering.'
    return
}
[IO.File]::WriteAllText($outputPath, $json, [Text.UTF8Encoding]::new($false))
"Wrote $outputPath. All 4 workflow variants match the Terraform rendering."
