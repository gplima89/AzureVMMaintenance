#Requires -Version 7.4

<#
.SYNOPSIS
Offline checks for the Deploy to Azure template (deploy/azuredeploy.json).
.DESCRIPTION
Does not sign in to Azure or deploy anything. Confirms the committed template
is current with the shared Terraform workflow module, that its defaults are
the safe first-deployment values, and that it keeps the same security
settings as the Terraform deployment. Requires Terraform on PATH because the
generator re-renders the workflow to prove the template is current.
.EXAMPLE
pwsh -NoProfile -File .\tests\Test-DeployTemplate.ps1
#>
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$script:Passed = 0
$script:Failed = 0

function Test-Case([string]$Name, [scriptblock]$Body) {
    try { & $Body; $script:Passed++; Write-Host "PASS: $Name" }
    catch { $script:Failed++; Write-Host "FAIL: $Name - $($_.Exception.Message)" -ForegroundColor Red }
}
function Assert-True([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }

$templatePath = Join-Path $repoRoot 'deploy\azuredeploy.json'
$template = Get-Content -LiteralPath $templatePath -Raw | ConvertFrom-Json -AsHashtable -Depth 200
$text = Get-Content -LiteralPath $templatePath -Raw
function Get-Resource([string]$Type) {
    # -NoEnumerate keeps a single match as a one-item array; otherwise [0] would
    # index into the resource's own properties.
    Write-Output -NoEnumerate @($template.resources | Where-Object { $_.type -eq $Type })
}

Test-Case 'Template is current and all workflow variants match Terraform' {
    $output = & pwsh -NoProfile -File (Join-Path $repoRoot 'tools\Build-AzureDeployTemplate.ps1') -Check 2>&1
    Assert-True ($LASTEXITCODE -eq 0) "Generator check failed: $($output -join ' ')"
}

Test-Case 'First deployment defaults are safe' {
    $p = $template.parameters
    Assert-True ($p.enableWorkflow.defaultValue -eq $false) 'Workflow must start disabled until Outlook is authorized.'
    Assert-True ($p.enableCheckpoints.defaultValue -eq $false) 'Button default should match the tested storage-free pilot.'
    Assert-True ($p.serviceNowInstanceUrl.defaultValue -eq '') 'ServiceNow must be off unless configured.'
    Assert-True (@($p.vmSenderPrincipalIds.defaultValue).Count -eq 0) 'No VM may be granted send access by default.'
    Assert-True ($p.senderGroupPrincipalId.defaultValue -eq '') 'No group may be granted send access by default.'
    Assert-True (-not $p.operationsEmail.Contains('defaultValue')) 'The recipient email must be supplied by the user.'
}

Test-Case 'Every form field has a description' {
    foreach ($name in $template.parameters.Keys) {
        Assert-True ([bool]$template.parameters[$name].metadata.description) "Parameter $name has no description."
    }
}

Test-Case 'No secrets or passwords are requested by the form' {
    foreach ($name in $template.parameters.Keys) {
        Assert-True ($template.parameters[$name].type -notin @('securestring', 'secureObject')) "Parameter $name requests a secret."
        Assert-True ($name -notmatch '(?i)password$') "Parameter $name looks like a password field."
    }
}

Test-Case 'Only GA API versions are used' {
    foreach ($match in [regex]::Matches($text, '"apiVersion":\s*"([^"]+)"')) {
        Assert-True ($match.Groups[1].Value -notmatch 'preview') "Preview API version $($match.Groups[1].Value)."
    }
}

Test-Case 'Only built-in role definition GUIDs are embedded' {
    $allowed = @('69a216fc-b8fb-44d8-bc22-1f3c2cd27a39', '4f6d3b9b-027b-4f4c-9142-0e5a2a2247e0', '0a9a7e1f-b9d0-4cc4-a60d-0319b160aaa3', '4633458b-17de-408a-b874-0445c86b69e6')
    foreach ($match in [regex]::Matches($text, '(?i)\b[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\b')) {
        Assert-True ($match.Value -in $allowed) "Unexpected identifier $($match.Value) in template."
    }
}

Test-Case 'Messaging and storage keep key-based access disabled' {
    $namespace = Get-Resource 'Microsoft.ServiceBus/namespaces'
    Assert-True ($namespace[0].sku.name -eq 'Standard' -and $namespace[0].properties.disableLocalAuth -eq $true) 'Service Bus must be Standard with local auth disabled.'
    $queue = (Get-Resource 'Microsoft.ServiceBus/namespaces/queues')[0].properties
    Assert-True ($queue.requiresDuplicateDetection -and $queue.deadLetteringOnMessageExpiration -and $queue.lockDuration -eq 'PT5M' -and $queue.maxDeliveryCount -eq 10) 'Queue settings differ from the Terraform deployment.'
    $storage = (Get-Resource 'Microsoft.Storage/storageAccounts')[0]
    Assert-True ($storage.condition -eq "[parameters('enableCheckpoints')]" -and $storage.properties.allowSharedKeyAccess -eq $false) 'Checkpoint storage must be optional and keyless.'
}

Test-Case 'Workflow starts disabled and selects one of the four generated variants' {
    $workflow = (Get-Resource 'Microsoft.Logic/workflows')[0]
    Assert-True ($workflow.properties.state -eq "[if(parameters('enableWorkflow'), 'Enabled', 'Disabled')]") 'Unexpected workflow state expression.'
    foreach ($variant in @('workflowEmail', 'workflowEmailCheckpoints', 'workflowServiceNow', 'workflowServiceNowCheckpoints')) {
        Assert-True ($workflow.properties.definition.Contains("variables('$variant')")) "Workflow does not select $variant."
        Assert-True ($template.variables.Contains($variant)) "Variant $variant is missing."
    }
}

Test-Case 'Storage-free variants contain no checkpoint storage calls' {
    foreach ($variant in @('workflowEmail', 'workflowServiceNow')) {
        $json = $template.variables[$variant] | ConvertTo-Json -Depth 100 -Compress
        Assert-True (-not $json.Contains('https://storage.azure.com/') -and -not $json.Contains('checkpointTableUrl')) "$variant calls checkpoint storage."
    }
}

Test-Case 'Role assignments are least privilege and scoped' {
    $assignments = Get-Resource 'Microsoft.Authorization/roleAssignments'
    Assert-True ($assignments.Count -eq 4) 'Expected receiver, VM sender, group sender and checkpoint assignments.'
    foreach ($assignment in $assignments) {
        Assert-True ($assignment.scope -match 'queues|tables') 'Role assignments must be scoped to the queue or checkpoint table.'
    }
    $keyVault = (Get-Resource 'Microsoft.Resources/deployments')[0]
    Assert-True ($keyVault.condition -eq "[variables('serviceNowEnabled')]") 'Key Vault access must be granted only when ServiceNow is configured.'
    Assert-True ($keyVault.properties.template.resources[0].scope -like '*Microsoft.KeyVault/vaults*') 'Key Vault role must be scoped to the vault.'
}

Test-Case 'README button points to this template on main' {
    $readme = Get-Content -LiteralPath (Join-Path $repoRoot 'README.md') -Raw
    $encoded = [uri]::EscapeDataString('https://raw.githubusercontent.com/gplima89/AzureVMMaintenance/main/deploy/azuredeploy.json')
    Assert-True ($readme.Contains("https://portal.azure.com/#create/Microsoft.Template/uri/$encoded")) 'README Deploy to Azure link is missing or points elsewhere.'
}

Write-Host "Results: $script:Passed passed; $script:Failed failed."
if ($script:Failed -gt 0) { exit 1 }
