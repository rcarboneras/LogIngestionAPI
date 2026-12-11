#requires -Version 5.1
<#
.SYNOPSIS
Deploys LI tables, DCR, Arc server ingestion permissions, and parser functions.
.DESCRIPTION
Requires Az.Accounts and Az.Resources. Run Connect-AzAccount first using an
identity with table/DCR/function write permissions and permission to assign roles.
Also requires read access to the existing Arc machine and workspace saved searches.
Checks the Windows Arc machine and its system-assigned identity, then deploys
incrementally into the existing workspace's resource group.
Reuses existing saved-search resource names only for matching _LI aliases.
Does not onboard, create, or modify the Arc machine or its identity.
.EXAMPLE
.\Deploy-ADObjectsToALA_Arc_v2.ps1 -SubscriptionId <subscription-id> `
    -ResourceGroupName <workspace-resource-group> -ValidateOnly
.EXAMPLE
$outputs = .\Deploy-ADObjectsToALA_Arc_v2.ps1 -SubscriptionId <subscription-id> `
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
    [string]$DeploymentName = 'Arc-vasw-LI',
    [string]$TemplateParameterFile = (Join-Path $PSScriptRoot 'templates\Arc-main.parameters.json'),
    [switch]$ValidateOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$templateFile = Join-Path $PSScriptRoot 'templates\Arc-main.json'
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
if (-not $parameterValues.parameters.PSObject.Properties['collectorArcResourceId']) {
    throw 'The parameter file must supply collectorArcResourceId for the existing Azure Arc machine.'
}
$arcResourceId = [string]$parameterValues.parameters.collectorArcResourceId.value
if ($arcResourceId -notmatch '^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[^/]+/providers/Microsoft\.HybridCompute/machines/[^/]+$') {
    throw 'collectorArcResourceId must be a full Microsoft.HybridCompute/machines resource ID.'
}
$arcResponse = Invoke-AzRestMethod -Path "${arcResourceId}?api-version=2025-01-13" `
    -Method GET -DefaultProfile $context -ErrorAction Stop
if ($arcResponse.StatusCode -ne 200) {
    throw "Unable to read collector Azure Arc machine '$arcResourceId': HTTP $($arcResponse.StatusCode)."
}
$arcMachine = $arcResponse.Content | ConvertFrom-Json
if (-not $arcMachine.PSObject.Properties['identity'] -or $null -eq $arcMachine.identity -or
    -not $arcMachine.identity.PSObject.Properties['type'] -or
    $arcMachine.identity.type -notmatch '(^|,\s*)SystemAssigned($|,)' -or
    -not $arcMachine.identity.PSObject.Properties['principalId'] -or
    [string]::IsNullOrWhiteSpace($arcMachine.identity.principalId)) {
    throw "Collector Arc machine '$arcResourceId' must have a system-assigned identity. Verify its Arc onboarding and agent configuration; the deployment does not modify the machine."
}
if (-not $arcMachine.PSObject.Properties['properties'] -or $null -eq $arcMachine.properties -or
    -not $arcMachine.properties.PSObject.Properties['osType'] -or
    $arcMachine.properties.osType -ine 'Windows') {
    throw 'The Arc AD collector requires a Windows Arc machine.'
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
    collectorArcPrincipalId = [string]$arcMachine.identity.principalId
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
    "Deploy LI tables, DCR, Arc permissions, and functions as '$DeploymentName' in Incremental mode"
)) {
    $deployment = New-AzResourceGroupDeployment -Name $DeploymentName @deploymentParameters
    if ($deployment.ProvisioningState -ne 'Succeeded') {
        throw "Deployment '$DeploymentName' finished with state '$($deployment.ProvisioningState)'."
    }
    [pscustomobject]@{
        CollectorArcResourceId = $deployment.Outputs['collectorArcResourceId'].Value
        CollectorArcPrincipalId = $deployment.Outputs['collectorArcPrincipalId'].Value
        DcrResourceId = $deployment.Outputs['dcrResourceId'].Value
        DcrImmutableId = $deployment.Outputs['dcrImmutableId'].Value
        LogsIngestionEndpoint = $deployment.Outputs['logsIngestionEndpoint'].Value
        TableNames = $deployment.Outputs['tableNames'].Value
        FunctionAliases = $deployment.Outputs['functionAliases'].Value
    }
}
