#requires -Version 5.1
<#
.SYNOPSIS
Collects AD inventory and sends it to the Azure Monitor Logs Ingestion API.
.DESCRIPTION
Runs on a Windows Azure VM with a system-assigned managed identity.
Requires the ActiveDirectory and Az.Accounts modules. Authenticates automatically
using the VM identity, which needs Monitoring Metrics Publisher on the DCR.
Does not use interactive logins, app credentials, or cached Azure sessions.
Deploy templates\main.json with Deploy-ADObjectsToALA_Vm_v2.ps1 first.
See README-V2.txt for deployment and usage.
The CSV columns are dc,isLAPSDeployed (0 or 1). Existing V1 tables are not modified.
.EXAMPLE
.\ADObjectsToALA_Vm_v2.ps1 -DomainList C:\VASW\domainlist.csv `
    -LogsIngestionEndpoint https://example.ingest.monitor.azure.com `
    -DcrImmutableId dcr-0123456789abcdef0123456789abcdef
#>
[CmdletBinding()]
param(
    [string]$DomainList = 'C:\VASW\domainlist.csv',
    [Parameter(Mandatory)]
    [ValidateScript({
        $uri = [uri]$_
        if (-not $uri.IsAbsoluteUri -or $uri.Scheme -ne 'https' -or
            $uri.AbsolutePath -ne '/' -or $uri.Query -or $uri.Fragment -or $uri.UserInfo) {
            throw 'Supply the HTTPS ingestion endpoint root, without a path, query, or credentials.'
        }
        $true
    })]
    [string]$LogsIngestionEndpoint,
    [Parameter(Mandatory)]
    [ValidatePattern('^dcr-[a-fA-F0-9]{32}$')]
    [string]$DcrImmutableId,
    [string]$AdminAuditGroup = 'Domain Admins',
    [string]$PawAuditGroup = 'PAWComputers',
    [bool]$PawAudit = $true,
    [bool]$AdminAudit = $true,
    [switch]$UseEventLog
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-CollectionStatus {
    param([string]$Message)
    Write-Information -MessageData $Message -InformationAction Continue
    if ($UseEventLog) {
        Write-EventLog -LogName Application -Source VASWDataToSentinel `
            -EntryType Information -EventId 1900 -Message $Message
    }
}

function ConvertTo-IngestionRecord {
    param(
        [Parameter(Mandatory)]$Element,
        [Parameter(Mandatory)][string[]]$Properties,
        [Parameter(Mandatory)][string]$TimeGenerated
    )
    $record = [ordered]@{ TimeGenerated = $TimeGenerated }
    foreach ($property in $Properties) {
        $name = $property -replace '-', '_'
        $value = [string]$Element.$property
        if ([Text.Encoding]::UTF8.GetByteCount($value) -gt 64000) {
            throw "Field '$property' exceeds 64,000 UTF-8 bytes; refusing silent truncation."
        }
        $record[$name] = $value
    }
    $record
}

function Send-IngestionRequest {
    param(
        [Parameter(Mandatory)][string]$Stream,
        [Parameter(Mandatory)][byte[]]$Body
    )
    $uri = '{0}/dataCollectionRules/{1}/streams/{2}?api-version=2023-01-01' -f `
        $LogsIngestionEndpoint.TrimEnd('/'), $DcrImmutableId, $Stream
    for ($attempt = 0; $attempt -le 5; $attempt++) {
        $token = Get-AzAccessToken -ResourceUrl 'https://monitor.azure.com/' `
            -DefaultProfile $ingestionContext -ErrorAction Stop
        $tokenText = if ($token.Token -is [securestring]) {
            [System.Net.NetworkCredential]::new('', $token.Token).Password
        } else {
            [string]$token.Token
        }
        $headers = @{
            Authorization = "Bearer $tokenText"
            'x-ms-client-request-id' = [guid]::NewGuid().ToString()
        }
        try {
            $response = Invoke-WebRequest -Uri $uri -Method Post -Headers $headers `
                -Body $Body -ContentType 'application/json; charset=utf-8' `
                -UseBasicParsing -TimeoutSec 120 -ErrorAction Stop
            if ([int]$response.StatusCode -ne 204) {
                throw "Unexpected ingestion status $($response.StatusCode) for $Stream."
            }
            return
        } catch {
            $responseProperty = $_.Exception.PSObject.Properties['Response']
            if ($null -eq $responseProperty) { throw }
            $httpResponse = $responseProperty.Value
            if ($null -eq $httpResponse) { throw }
            $status = [int]$httpResponse.StatusCode
            if ($attempt -eq 5 -or ($status -notin @(408, 429, 500, 502, 503, 504))) {
                throw
            }
            $delay = [int][Math]::Pow(2, $attempt + 1)
            # Windows PowerShell and PowerShell 7 expose response headers differently.
            if ($httpResponse -is [System.Net.HttpWebResponse]) {
                $retryAfter = [string]$httpResponse.Headers['Retry-After']
            } else {
                $retryAfter = [string]$httpResponse.Headers.RetryAfter
            }
            if ($retryAfter) {
                $seconds = 0
                $retryDate = [datetimeoffset]::MinValue
                if ([int]::TryParse($retryAfter, [ref]$seconds)) {
                    $delay = [Math]::Max($delay, $seconds)
                } elseif ([datetimeoffset]::TryParse($retryAfter, [ref]$retryDate)) {
                    $delay = [Math]::Max($delay, [Math]::Ceiling(($retryDate - [datetimeoffset]::UtcNow).TotalSeconds))
                }
            }
            Write-Warning "HTTP $status sending $Stream. Retrying in $delay seconds (retry $($attempt + 1)/5)."
            Start-Sleep -Seconds $delay
        } finally {
            $headers.Clear()
            $tokenText = $null
        }
    }
}

function Send-ADCollection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Table,
        [Parameter(Mandatory)][string[]]$Properties,
        [Parameter(Mandatory)][string]$TimeGenerated,
        [Parameter(ValueFromPipeline)]$InputObject
    )
    begin {
        $batch = [Collections.Generic.List[string]]::new()
        $batchBytes = 2
        $total = 0
        $stream = "Custom-$Table"
    }
    process {
        if ($null -ne $InputObject) {
            $record = ConvertTo-IngestionRecord -Element $InputObject `
                -Properties $Properties -TimeGenerated $TimeGenerated
            $json = ConvertTo-Json -InputObject $record -Compress -Depth 4
            $recordBytes = [Text.Encoding]::UTF8.GetByteCount($json)
            if ($recordBytes + 2 -gt 1000000) {
                throw "A single record exceeds the 1,000,000-byte request budget for $Table."
            }
            $separatorBytes = [int]($batch.Count -gt 0)
            if ($batchBytes + $separatorBytes + $recordBytes -gt 1000000) {
                $body = [Text.Encoding]::UTF8.GetBytes('[' + ($batch -join ',') + ']')
                Send-IngestionRequest -Stream $stream -Body $body
                $total += $batch.Count
                $batch.Clear()
                $batchBytes = 2
                $separatorBytes = 0
            }
            $batch.Add($json)
            $batchBytes += $separatorBytes + $recordBytes
        }
    }
    end {
        if ($batch.Count -gt 0) {
            $body = [Text.Encoding]::UTF8.GetBytes('[' + ($batch -join ',') + ']')
            Send-IngestionRequest -Stream $stream -Body $body
            $total += $batch.Count
        }
        Write-CollectionStatus "$Table : $total records accepted by the Logs Ingestion API."
    }
}

Import-Module ActiveDirectory -ErrorAction Stop
Import-Module Az.Accounts -ErrorAction Stop
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$null = Disable-AzContextAutosave -Scope Process -ErrorAction Stop
$ingestionContext = (Connect-AzAccount -Identity -SkipContextPopulation -Scope Process -ErrorAction Stop).Context
if ($null -eq $ingestionContext) {
    throw 'Azure VM managed-identity authentication did not return a context. Enable the VM system-assigned identity and verify IMDS connectivity.'
}
if ($UseEventLog -and -not [Diagnostics.EventLog]::SourceExists('VASWDataToSentinel')) {
    throw 'Create the VASWDataToSentinel Application event source as administrator before using -UseEventLog.'
}
$domains = @(Import-Csv -LiteralPath $DomainList)
if ($domains.Count -eq 0) { throw 'The domain CSV is empty.' }
foreach ($domain in $domains) {
    if (-not $domain.PSObject.Properties['dc'] -or
        -not $domain.PSObject.Properties['isLAPSDeployed'] -or
        [string]::IsNullOrWhiteSpace($domain.dc) -or $domain.isLAPSDeployed -notin @('0', '1')) {
        throw 'Every CSV row must contain dc and isLAPSDeployed (0 or 1).'
    }
}

$userProperties = @(
    'accountExpires', 'adminCount', 'DistinguishedName', 'Enabled', 'GivenName',
    'msDS-PrincipalName', 'Name', 'ObjectClass', 'ObjectGUID', 'pwdLastSet',
    'SamAccountName', 'SID', 'Surname', 'userAccountControl', 'UserPrincipalName',
    'whenChanged', 'whenCreated', 'lastLogonTimestamp'
)
$gmsaProperties = @($userProperties | Where-Object { $_ -ne 'Surname' }) + @(
    'msDS-ManagedPasswordInterval', 'PrincipalsAllowedToRetrieveManagedPassword'
)
$computerProperties = @(
    'accountExpires', 'DistinguishedName', 'DNSHostName', 'Enabled', 'lastLogonTimestamp',
    'msDS-PrincipalName', 'Name', 'ObjectClass', 'ObjectGUID', 'OperatingSystem',
    'primaryGroupID', 'pwdLastSet', 'SamAccountName', 'SID', 'userAccountControl',
    'UserPrincipalName', 'whenChanged', 'whenCreated'
)
$groupProperties = @(
    'DistinguishedName', 'GroupCategory', 'msDS-PrincipalName', 'Name',
    'ObjectGUID', 'SamAccountName', 'SID', 'adminCount'
)
$timeGenerated = [datetime]::UtcNow.ToString('o')
Write-CollectionStatus 'ADObjectsToALA V2 STARTED'
foreach ($domain in $domains) {
    Write-CollectionStatus "Collecting AD objects from $($domain.dc)"
    Get-ADUser -Filter * -Server $domain.dc -Properties $userProperties |
        Send-ADCollection -Table VASW_users_LI_CL -Properties $userProperties -TimeGenerated $timeGenerated
    Get-ADServiceAccount -Filter * -Server $domain.dc -Properties $gmsaProperties |
        Send-ADCollection -Table VASW_users_LI_CL -Properties $gmsaProperties -TimeGenerated $timeGenerated
    $properties = $computerProperties
    if ($domain.isLAPSDeployed -eq '1') {
        $properties = $computerProperties + 'ms-Mcs-AdmPwdExpirationTime'
    }
    Get-ADComputer -Filter * -Server $domain.dc -Properties $properties |
        Send-ADCollection -Table VASW_computers_LI_CL -Properties $properties -TimeGenerated $timeGenerated
    Get-ADGroup -Filter * -Server $domain.dc -Properties $groupProperties |
        Send-ADCollection -Table VASW_groups_LI_CL -Properties $groupProperties -TimeGenerated $timeGenerated
    if ($PawAudit) {
        Get-ADGroupMember -Identity $PawAuditGroup -Server $domain.dc -Recursive |
            Send-ADCollection -Table VASW_pawaudit_LI_CL -Properties distinguishedName -TimeGenerated $timeGenerated
    }
    if ($AdminAudit) {
        Get-ADGroupMember -Identity $AdminAuditGroup -Server $domain.dc |
            Send-ADCollection -Table VASW_adminaudit_LI_CL -Properties distinguishedName -TimeGenerated $timeGenerated
    }
}
Write-CollectionStatus 'ADObjectsToALA V2 FINISHED'
