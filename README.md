# AD inventory with the Azure Monitor Logs Ingestion API

Collect Active Directory inventory from a Windows **Azure VM** or an
**Azure Arc-enabled server**, ingest it using a system-assigned managed identity,
and explore it with the Visual Auditing Security Workbook.

No workspace shared keys, application secrets, or customer-specific settings are
included. The legacy Data Collector API script, AMA Workbook, and migration
spreadsheet are intentionally excluded.

## What is included

| Purpose | Azure VM | Azure Arc |
| --- | --- | --- |
| Infrastructure deployer | [Deploy-ADObjectsToALA_Vm_v2.ps1](Deploy-ADObjectsToALA_Vm_v2.ps1) | [Deploy-ADObjectsToALA_Arc_v2.ps1](Deploy-ADObjectsToALA_Arc_v2.ps1) |
| Native ARM template | [templates/main.json](templates/main.json) | [templates/Arc-main.json](templates/Arc-main.json) |
| Example parameters | [templates/main.parameters.json](templates/main.parameters.json) | [templates/Arc-main.parameters.json](templates/Arc-main.parameters.json) |
| AD collector | [ADObjectsToALA_Vm_v2.ps1](ADObjectsToALA_Vm_v2.ps1) | [ADObjectsToALA_Arc_v2.ps1](ADObjectsToALA_Arc_v2.ps1) |
| Detailed instructions | [README-V2.txt](README-V2.txt) | [Arc-README-V2.txt](Arc-README-V2.txt) |

Also included:

- [Domain CSV example](examples/domainlist.example.csv).
- [Logs Ingestion Workbook](workbooks/Visual-Auditing-Security-LI.workbook).
- [Upstream attribution and MIT license](THIRD-PARTY-NOTICES.txt).

## 1. Prerequisites

- An **existing Log Analytics workspace** and its resource group, subscription,
  and exact workspace region.
- An existing Windows Azure VM with system-assigned identity enabled, **or** a
  connected Windows Arc server with its system-assigned identity.
- Deployment host: Windows PowerShell 5.1 or PowerShell 7, `Az.Accounts`, and
  `Az.Resources`. Sign in as an administrator with deployment/table/DCR and
  saved-search write permissions, role-assignment permissions, and read access to
  the collector resource. Cross-subscription collectors must be in the same tenant.
- Collector: the RSAT `ActiveDirectory` module, domain DNS/DC connectivity, and a
  domain account or gMSA with AD read permissions. The Azure VM collector also
  requires `Az.Accounts`. Arc uses the local agent identity endpoint instead.
- On Arc, the execution account must be in local **Hybrid Agent Extension
  Applications** or **Administrators**. Start a new session after changing membership.
- Outbound HTTPS to the Azure ingestion endpoint and the relevant identity
  services. VM IMDS must bypass proxies. See the platform-specific instructions.

The deployment does **not** create a workspace, VM, Arc onboarding, scheduled
task, event-data connector, or private-link network.

## 2. Configure and deploy infrastructure

Run commands from the repository root. Make a local parameter copy; do not put
real environment settings in the tracked example:

```powershell
# Azure VM
Copy-Item .\templates\main.parameters.json .\templates\main.local.parameters.json

# OR Azure Arc
Copy-Item .\templates\Arc-main.parameters.json .\templates\Arc-main.local.parameters.json
```

In the local copy, replace `<workspace-name>`, `<workspace-region>`, and the
collector resource ID placeholders. Keep `dataCollectionEndpointId` empty for
public ingestion. Do not supply a principal ID: the deployer discovers it.

```powershell
Connect-AzAccount -Tenant '<tenant-id>'

# Azure VM: validate first, then deploy.
$deployment = @{
    SubscriptionId = '<subscription-id>'
    ResourceGroupName = '<workspace-resource-group>'
    TemplateParameterFile = '.\templates\main.local.parameters.json'
}
.\Deploy-ADObjectsToALA_Vm_v2.ps1 @deployment -ValidateOnly
$outputs = .\Deploy-ADObjectsToALA_Vm_v2.ps1 @deployment
$outputs | Format-List

# For Arc, use these instead of the VM commands:
# $deployment.TemplateParameterFile = '.\templates\Arc-main.local.parameters.json'
# .\Deploy-ADObjectsToALA_Arc_v2.ps1 @deployment -ValidateOnly
# $outputs = .\Deploy-ADObjectsToALA_Arc_v2.ps1 @deployment
```

Each ARM template creates/updates:

| Table | Parser function |
| --- | --- |
| `VASW_users_LI_CL` (users and gMSAs) | `VASWUsersParser_LI` |
| `VASW_computers_LI_CL` | `VASWComputersParser_LI` |
| `VASW_groups_LI_CL` | `VASWGroupParser_LI` |
| `VASW_pawaudit_LI_CL` | `VASWPawAuditParser_LI` |
| `VASW_adminaudit_LI_CL` | `VASWAdminAuditParser_LI` |

It also deploys a **Direct DCR**, its five streams, and **Monitoring Metrics
Publisher** for the collector identity at DCR scope. Existing matching LI
functions are discovered by alias and updated using their current resource names.
Older tables and unsuffixed functions are not migrated or removed.

Deployments are incremental. `-WhatIf` validates and reports the deployment
action; it is **not** an ARM resource-change preview. `-ValidateOnly` returns no
deployment outputs.

The VM and Arc variants use the same default DCR/table/function names. They can
share a workspace, but collecting the same domains twice causes duplicate data
and costs. Use a different `dcrName` for separate DCRs if needed.

For private link, supply an existing DCE in the workspace region and configure
AMPLS, private DNS, and connectivity separately. Use the **DCE's**
`logsIngestion` endpoint rather than the public DCR endpoint output.

## 3. Collect and upload AD data

On the selected collector, create `C:\VASW\domainlist.csv` using
[the example](examples/domainlist.example.csv) and replace `dc01.example.com` with
your DC's DNS name. Add one row per domain/DC to query. Set `isLAPSDeployed` to
`1` only if that domain has the **legacy** `ms-Mcs-AdmPwdExpirationTime` attribute.
No LAPS passwords are collected. Windows LAPS attributes are not collected by
this version.

```powershell
# Run on the Azure VM under the AD-authorized domain account/gMSA:
.\ADObjectsToALA_Vm_v2.ps1 `
    -DomainList 'C:\VASW\domainlist.csv' `
    -LogsIngestionEndpoint 'https://<host>.ingest.monitor.azure.com' `
    -DcrImmutableId 'dcr-<32-hex-digits>'

# On Arc use ADObjectsToALA_Arc_v2.ps1 with the same arguments instead.
```

Use the deployment's `LogsIngestionEndpoint` and `DcrImmutableId`, **not** the
DCR ARM resource ID. No interactive Azure login is needed on the collector.
Managed identity authorizes Azure ingestion only; the execution account
authorizes AD reads.

Defaults audit the `Domain Admins` group (direct membership) and `PAWComputers`
(recursive membership). Supply `-AdminAuditGroup` / `-PawAuditGroup` for other
names or localized domains. If either group is unavailable or not required,
disable that audit with `-AdminAudit $false` / `-PawAudit $false`. An enabled
audit with a missing group fails rather than silently skipping it.

See the platform-specific instructions for scheduling and optional event logging.
Run regularly: computer/group/audit parsers use a 24-hour lookback; users use
30 days. Snapshots are not a transactional AD export.

Requests are UTF-8 JSON arrays, batched below 1,000,000 bytes. Oversized fields
and records fail explicitly. Transient errors are retried; a failed run may have
already ingested earlier batches. Re-running can create duplicates. HTTP 204
means accepted, not immediately queryable.

## 4. Import and configure the Workbook

1. In the Azure portal, open **Azure Monitor > Workbooks**, create a new Workbook,
   enter edit mode, and open **Advanced Editor**.
2. Select the **Gallery Template** editor type and replace the JSON with the
   contents of [Visual-Auditing-Security-LI.workbook](workbooks/Visual-Auditing-Security-LI.workbook).
3. Apply and save it into your subscription/resource group.
4. Select your **Subscription** and **Workspace**. No customer resource IDs are
   preselected.
5. Supply **Legacy LAPS password schema GUID (per forest)**. Its previous
   environment-specific value has been removed. The parameter is visible and
   required; configure it before running the Workbook.

Obtain that GUID locally from the relevant AD forest, not from an old customer's
Workbook. With the AD module, use a DC in that forest:

```powershell
$dc = 'dc01.example.com'
$schema = (Get-ADRootDSE -Server $dc).schemaNamingContext
$attribute = Get-ADObject -Server $dc -SearchBase $schema `
    -LDAPFilter '(lDAPDisplayName=ms-Mcs-AdmPwd)' -Properties schemaIDGUID
if ($null -eq $attribute) {
    throw 'The legacy LAPS password attribute is not installed in this forest.'
}
([guid]::new([byte[]]$attribute.schemaIDGUID)).Guid
```

If legacy LAPS is not installed, you can make `LAPSPasswordGUID` optional in your
own Workbook copy, but **do not use its LAPS Audit tab with an empty GUID**:
an empty `contains` filter can match unrelated directory-access events.
This Workbook's LAPS audit supports one schema GUID at a time; select the
appropriate forest when using it.

The existing visual layout and queries are retained. Empty legacy title
formatters and null chart options were normalized for the public Workbook JSON
schema. Inventory queries use the deployed LI parser aliases. The event-auditing tabs still require **`SecurityEvent` and
`Event`** data, appropriate Windows audit policy/SACL configuration, and separate
event ingestion. The AD collector does not populate those tables. Empty event
tabs do not prove that no security events occurred.

## 5. Verify in your environment

After deployment, allow RBAC propagation (potentially 30 minutes), run a test
collection, and allow initial data visibility (potentially 10-15 minutes).
In Logs:

```kusto
union withsource=TableName VASW_users_LI_CL, VASW_computers_LI_CL,
    VASW_groups_LI_CL, VASW_pawaudit_LI_CL, VASW_adminaudit_LI_CL
| where TimeGenerated > ago(1h)
| summarize Rows=count(), LastSnapshot=max(TimeGenerated) by TableName
```

An intentionally disabled or empty audit need not have rows. Then run each
parser, for example `VASWUsersParser_LI()`, and open the Workbook to confirm
counts, filters, and visuals with your own data. Compare against AD before
switching off any previous collector. Live deployment, AD/Arc authentication,
KQL execution, and portal rendering require validation in your Azure environment.

## Keeping customer data out of Git

- Keep real parameter files in `*.local.parameters.json`; keep domain CSVs,
  deployment outputs, and exported results outside the tracked examples.
- `.gitignore` excludes local settings, CSV data (except the example), logs,
  spreadsheets, and common key/certificate files. It is not a secrets scanner.
- Do not commit credentials, workspace keys, tokens, AD exports, screenshots
  containing identities, or exported Workbooks with saved resource selections.
- Review `git status` and staged changes before every commit. Never force-add
  ignored customer configuration. Rotate any credentials previously disclosed
  by legacy shared-key collectors.
- Public Microsoft role/audit-policy GUIDs and Workbook internal item identifiers
  are not customer bindings and are retained.

## Attribution

The Workbook and parsers derive from the
[Visual Auditing Security Workbook with Microsoft Sentinel](https://github.com/dmrellan/Visual-Auditing-Security-Workbook-with-Microsoft-Sentinel).
See [THIRD-PARTY-NOTICES.txt](THIRD-PARTY-NOTICES.txt) for its MIT notice.
