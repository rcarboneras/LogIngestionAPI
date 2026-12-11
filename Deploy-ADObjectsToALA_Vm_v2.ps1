#requires -Version 5.1
<#
.SYNOPSIS
Deploys the AD inventory tables, DCR, ingestion permissions, and parser functions.
.DESCRIPTION
Requires Az.Accounts and Az.Resources. Run Connect-AzAccount first using an
identity with table/DCR/function write permissions and permission to assign roles.
Also requires read access to the existing collector Azure VM and saved searches.
Checks that its system-assigned identity is enabled, then deploys incrementally
into the existing workspace's resource group and grants that VM access to the DCR.
Reuses existing saved-search resource names by function alias when updating parsers.
Does not create/update the VM or change its identity configuration.
.EXAMPLE
.\Deploy-ADObjectsToALA_Vm_v2.ps1 -SubscriptionId <subscription-id> `
    -ResourceGroupName <workspace-resource-group> -ValidateOnly
.EXAMPLE
$outputs = .\Deploy-ADObjectsToALA_Vm_v2.ps1 -SubscriptionId <subscription-id> `
    -ResourceGroupName <workspace-resource-group>
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [guid]$SubscriptionId,
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$ResourceGroupName,
    [ValidateNotNullOrEmpty()]
    [string]$DeploymentName = 'vasw-LI',
    [string]$TemplateParameterFile = (Join-Path $PSScriptRoot 'templates\main.parameters.json'),
    [switch]$ValidateOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$templateFile = Join-Path $PSScriptRoot 'templates\main.json'
$null = Get-Item -LiteralPath $templateFile -ErrorAction Stop
$parameterFile = (Get-Item -LiteralPath $TemplateParameterFile -ErrorAction Stop).FullName

Import-Module Az.Accounts -ErrorAction Stop
Import-Module Az.Resources -ErrorAction Stop
if (-not (Get-AzContext)) {
    throw 'No Azure session. Run Connect-AzAccount before invoking this script.'
}
$context = Set-AzContext -SubscriptionId $SubscriptionId.ToString() -ErrorAction Stop

$parameterValues = Get-Content -LiteralPath $parameterFile -Raw | ConvertFrom-Json
$template = Get-Content -LiteralPath $templateFile -Raw | ConvertFrom-Json
if (-not $parameterValues.parameters.PSObject.Properties['collectorVmResourceId']) {
    throw 'The parameter file must supply collectorVmResourceId for the existing Azure VM.'
}
$vmResourceId = [string]$parameterValues.parameters.collectorVmResourceId.value
if ($vmResourceId -notmatch '^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[^/]+/providers/Microsoft\.Compute/virtualMachines/[^/]+$') {
    throw 'collectorVmResourceId must be a full Microsoft.Compute/virtualMachines resource ID.'
}
$vmResponse = Invoke-AzRestMethod -Path "${vmResourceId}?api-version=2024-07-01" `
    -Method GET -DefaultProfile $context -ErrorAction Stop
if ($vmResponse.StatusCode -ne 200) {
    throw "Unable to read collector Azure VM '$vmResourceId': HTTP $($vmResponse.StatusCode)."
}
$vm = $vmResponse.Content | ConvertFrom-Json
if (-not $vm.PSObject.Properties['identity'] -or $null -eq $vm.identity -or
    -not $vm.identity.PSObject.Properties['type'] -or
    $vm.identity.type -notmatch '(^|,\s*)SystemAssigned($|,)' -or
    -not $vm.identity.PSObject.Properties['principalId'] -or
    [string]::IsNullOrWhiteSpace($vm.identity.principalId)) {
    throw "Enable the system-assigned managed identity on collector VM '$vmResourceId' before deploying. The deployment does not modify the VM."
}

$workspaceName = [string]$parameterValues.parameters.workspaceName.value
$workspaceId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.OperationalInsights/workspaces/$workspaceName"
$searchResponse = Invoke-AzRestMethod -Path "$workspaceId/savedSearches?api-version=2023-09-01" `
    -Method GET -DefaultProfile $context -ErrorAction Stop
if ($searchResponse.StatusCode -ne 200) {
    throw "Unable to list workspace functions: HTTP $($searchResponse.StatusCode)."
}
$searchResult = @($searchResponse.Content | ConvertFrom-Json)
if ($searchResponse.Content.TrimStart().StartsWith('[')) {
    $savedSearches = $searchResult
} elseif ($searchResult.Count -eq 1 -and $searchResult[0].PSObject.Properties['value'] -and
    $searchResult[0].value -is [array]) {
    $savedSearches = @($searchResult[0].value)
} else {
    throw 'Unexpected saved-search list response from Azure.'
}
$savedSearchNames = @{}
foreach ($function in $template.variables.functions) {
    $alias = $function.alias
    $existing = @($savedSearches | Where-Object {
        $_.properties.PSObject.Properties['functionAlias'] -and $_.properties.functionAlias -eq $alias
    })
    if ($existing.Count -gt 1) {
        throw "Multiple saved searches use function alias '$alias'. Resolve the duplicate aliases before deploying."
    }
    $resourceName = if ($existing.Count -eq 1) {
        ($existing[0].id -split '/')[-1]
    } else {
        $template.parameters.savedSearchNames.defaultValue.$alias
    }
    if ($existing.Count -eq 0 -and @($savedSearches | Where-Object {
        ($_.id -split '/')[-1] -eq $resourceName
    }).Count -gt 0) {
        throw "Saved-search resource '$resourceName' already exists with a different function alias. Resolve the name conflict before deploying."
    }
    $savedSearchNames[$alias] = $resourceName
}

$deploymentParameters = @{
    ResourceGroupName = $ResourceGroupName
    TemplateFile = $templateFile
    TemplateParameterFile = $parameterFile
    collectorVmPrincipalId = [string]$vm.identity.principalId
    savedSearchNames = $savedSearchNames
    Mode = 'Incremental'
    DefaultProfile = $context
    ErrorAction = 'Stop'
}
$validationErrors = @(Test-AzResourceGroupDeployment @deploymentParameters)
if ($validationErrors.Count -gt 0) {
    throw "ARM validation failed:`n$($validationErrors | Out-String)"
}
if ($ValidateOnly) {
    Write-Information 'ARM template validation succeeded. No resources were deployed.' -InformationAction Continue
    return
}

if ($PSCmdlet.ShouldProcess(
    "subscription $SubscriptionId, resource group $ResourceGroupName",
    "Deploy LI tables, DCR, permissions, and functions as '$DeploymentName' in Incremental mode"
)) {
    $deployment = New-AzResourceGroupDeployment -Name $DeploymentName @deploymentParameters
    if ($deployment.ProvisioningState -ne 'Succeeded') {
        throw "Deployment '$DeploymentName' finished with state '$($deployment.ProvisioningState)'."
    }
    [pscustomobject]@{
        CollectorVmResourceId = $deployment.Outputs['collectorVmResourceId'].Value
        CollectorVmPrincipalId = $deployment.Outputs['collectorVmPrincipalId'].Value
        DcrResourceId = $deployment.Outputs['dcrResourceId'].Value
        DcrImmutableId = $deployment.Outputs['dcrImmutableId'].Value
        LogsIngestionEndpoint = $deployment.Outputs['logsIngestionEndpoint'].Value
        TableNames = $deployment.Outputs['tableNames'].Value
        FunctionAliases = $deployment.Outputs['functionAliases'].Value
    }
}
