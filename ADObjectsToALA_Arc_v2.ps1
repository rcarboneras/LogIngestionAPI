#requires -Version 5.1
<#
.SYNOPSIS
Collects AD inventory on an Azure Arc-enabled Windows server for Logs Ingestion.
.DESCRIPTION
Requires the ActiveDirectory module and a connected Azure Connected Machine Agent.
Uses the Arc server's system-assigned identity through the local HIMDS endpoint.
The execution account must belong to the local Hybrid Agent Extension Applications
or Administrators group, and have AD read permissions. No Az.Accounts module,
interactive Azure login, or application credentials are required by the collector.
Deploy templates\Arc-main.json with Deploy-ADObjectsToALA_Arc_v2.ps1 first.
See Arc-README-V2.txt. CSV columns are dc,isLAPSDeployed (0 or 1).
.EXAMPLE
.\ADObjectsToALA_Arc_v2.ps1 -DomainList C:\VASW\domainlist.csv `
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
$script:arcAccessToken = $null

function Write-CollectionStatus {
    param([string]$Message)
    Write-Information -MessageData $Message -InformationAction Continue
    if ($UseEventLog) {
        Write-EventLog -LogName Application -Source VASWDataToSentinel `
            -EntryType Information -EventId 1900 -Message $Message
    }
}

function Invoke-ArcIdentityRequest {
    param([string]$Secret)
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $response = $null
    try {
        $client.Timeout = [timespan]::FromSeconds(30)
        $client.DefaultRequestHeaders.Add('Metadata', 'true')
        if ($PSBoundParameters.ContainsKey('Secret')) {
            $client.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Basic', $Secret)
        }
        $resource = [uri]::EscapeDataString('https://monitor.azure.com/')
        $uri = "http://localhost:40342/metadata/identity/oauth2/token?api-version=2020-06-01&resource=$resource"
        $response = $client.GetAsync($uri).GetAwaiter().GetResult()
        [pscustomobject]@{
            StatusCode = [int]$response.StatusCode
            Challenges = @($response.Headers.WwwAuthenticate | ForEach-Object { $_.ToString() })
            Content = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        }
    } finally {
        if ($null -ne $response) { $response.Dispose() }
        $client.Dispose()
    }
}

function Get-ArcAccessToken {
    if ($null -ne $script:arcAccessToken -and
        $script:arcAccessToken.ExpiresOn -gt [datetimeoffset]::UtcNow.AddMinutes(5)) {
        return $script:arcAccessToken.AccessToken
    }
    $challenge = Invoke-ArcIdentityRequest
    if ($challenge.StatusCode -ne 401) {
        throw "Expected HTTP 401 from the Arc identity challenge, received HTTP $($challenge.StatusCode). Verify the Connected Machine Agent and HIMDS service."
    }
    $basicChallenges = @($challenge.Challenges | Where-Object { $_ -match '^Basic\s+realm=' })
    if ($basicChallenges.Count -ne 1 -or
        $basicChallenges[0] -notmatch '^Basic\s+realm=(?:"(?<path>[^"]+)"|(?<path>[^"]+))$') {
        throw 'Arc identity endpoint did not return a valid Basic realm challenge.'
    }
    $secretPath = [IO.Path]::GetFullPath($Matches['path'])
    $tokenDirectory = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'AzureConnectedMachineAgent\Tokens'
    if (-not [string]::Equals([IO.Path]::GetDirectoryName($secretPath), $tokenDirectory, [StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetExtension($secretPath) -ine '.key') {
        throw 'Arc identity challenge must reference a .key file directly in the agent Tokens directory.'
    }
    $secretFile = Get-Item -LiteralPath $secretPath -ErrorAction Stop
    if ($secretFile.PSIsContainer -or $secretFile.Length -gt 4096) {
        throw 'Arc identity challenge file must be a regular file no larger than 4,096 bytes.'
    }
    $secret = $null
    try {
        $secret = [string](Get-Content -LiteralPath $secretPath -Raw -ErrorAction Stop)
        $secret = $secret.Trim()
        if ([string]::IsNullOrWhiteSpace($secret)) {
            throw 'The Arc identity challenge file is empty.'
        }
        $response = Invoke-ArcIdentityRequest -Secret $secret
    } finally {
        $secret = $null
    }
    if ($response.StatusCode -ne 200) {
        throw "Arc managed-identity token request failed: HTTP $($response.StatusCode). Check the agent and local identity permissions."
    }
    $token = $response.Content | ConvertFrom-Json
    $expiresOn = 0L
    if ($null -eq $token -or -not $token.PSObject.Properties['access_token'] -or
        [string]::IsNullOrWhiteSpace([string]$token.access_token) -or
        -not $token.PSObject.Properties['expires_on'] -or
        -not [long]::TryParse([string]$token.expires_on, [ref]$expiresOn)) {
        throw 'Arc identity endpoint returned an invalid access token or expiry.'
    }
    $expiry = [datetimeoffset]::FromUnixTimeSeconds($expiresOn)
    if ($expiry -le [datetimeoffset]::UtcNow) {
        throw 'Arc identity endpoint returned an expired access token.'
    }
    $script:arcAccessToken = [pscustomobject]@{
        AccessToken = [string]$token.access_token
        ExpiresOn = $expiry
    }
    $script:arcAccessToken.AccessToken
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
        $tokenText = Get-ArcAccessToken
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

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'This collector requires a Windows Azure Arc-enabled server with the ActiveDirectory module.'
}
Import-Module ActiveDirectory -ErrorAction Stop
Add-Type -AssemblyName System.Net.Http
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$null = Get-ArcAccessToken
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
Write-CollectionStatus 'Arc-ADObjectsToALA V2 STARTED'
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
Write-CollectionStatus 'Arc-ADObjectsToALA V2 FINISHED'
