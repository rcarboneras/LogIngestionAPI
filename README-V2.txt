AD inventory - Logs Ingestion API migration
=========================================

Files
  ADObjectsToALA_Vm_v2.ps1     New collector; leaves the V1 script unchanged.
  templates\main.json         Single native ARM template: five LI tables, one Direct
                             DCR, VM ingestion permissions, and five parser functions.
  Deploy-ADObjectsToALA_Vm_v2.ps1 PowerShell validation and incremental deployment.
  templates\main.parameters.json
                             Deployment parameters to edit.

1. Deploy Azure resources
-------------------------
Use an existing workspace. Deploy in its resource group and supply its exact
region as workspaceLocation. It does NOT migrate or change the old tables.
You need table/DCR write permissions, saved-search read/write permissions, and
permission to assign roles.

The collector runs on an existing Windows Azure VM. On that VM's Azure portal
Identity page, enable System assigned identity and save before deploying.
If other identities are attached, leave them in place. The deployment does not
create a VM or modify its identity configuration.

Copy templates\main.parameters.json to templates\main.local.parameters.json.
Edit only your local copy (ignored by Git). Set the workspace name, its region, and
collectorVmResourceId: the full Azure resource ID of the collector VM, for example:
  /subscriptions/<subscription-id>/resourceGroups/<vm-resource-group>/providers/Microsoft.Compute/virtualMachines/<vm-name>

The deployment script obtains the VM's system-assigned principal ID automatically
and supplies collectorVmPrincipalId to the template, which assigns Monitoring
Metrics Publisher at DCR scope. Do not add a principal ID to the parameter file:
the script supplies the current value from Azure. There is no app registration,
client ID, client secret, certificate, or manually entered principal ID.
ServicePrincipal in the ARM role assignment is the Entra representation of a
managed identity; it does not mean you must create an application.
The VM may be in a different resource group/subscription in the same Entra tenant.
The deployment identity needs read access to that VM as well as the deployment
and role-assignment permissions in the workspace resource group.

Install Az.Accounts and Az.Resources on the deployment host if not already
available. No Azure CLI or template compilation tools are required.
From this directory, in PowerShell:

  Connect-AzAccount -Tenant <tenant-id>
  .\Deploy-ADObjectsToALA_Vm_v2.ps1 -SubscriptionId <subscription-id> -ResourceGroupName <workspace-resource-group> -TemplateParameterFile .\templates\main.local.parameters.json -ValidateOnly
  $outputs = .\Deploy-ADObjectsToALA_Vm_v2.ps1 -SubscriptionId <subscription-id> -ResourceGroupName <workspace-resource-group> -TemplateParameterFile .\templates\main.local.parameters.json
  $outputs | Format-List

The script selects the workspace subscription, checks the VM's system-assigned
identity, and discovers existing _LI parser functions by alias so their saved-search
resource names are reused. It then validates and deploys everything together in
Incremental mode. Duplicate function aliases and preflight/validation failures
stop deployment. Unrelated saved searches and resources are not removed.
Use -TemplateParameterFile to specify another parameter file. -WhatIf performs
validation and reports the deployment action without creating resources; it is
not an Azure resource-change preview. -ValidateOnly only validates, and returns
no deployment outputs. Both require an authenticated Azure session.

Save dcrImmutableId and logsIngestionEndpoint from the outputs. The immutable ID
starts with dcr-; it is NOT the ARM resource ID. Each input stream is named
Custom-<table-name>, for example Custom-VASW_pawaudit_LI_CL.

A Direct DCR supplies its own public ingestion endpoint; no DCE is needed for
public access. For private link, supply an existing DCE resource ID in the
parameters, configure its AMPLS association/private DNS/network access separately,
and use that DCE's logsIngestion endpoint instead of the DCR endpoint output.
The DCE must be in the workspace region.

Parser functions included in the deployment
-------------------------------------------
The same template deploys these five functions after creating the LI tables:
  VASWAdminAuditParser_LI -> VASW_adminaudit_LI_CL
  VASWComputersParser_LI  -> VASW_computers_LI_CL
  VASWGroupParser_LI      -> VASW_groups_LI_CL
  VASWPawAuditParser_LI   -> VASW_pawaudit_LI_CL
  VASWUsersParser_LI      -> VASW_users_LI_CL

Function aliases have an _LI suffix to coexist with the older parsers. The
workbook-facing output columns still match the upstream parsers. In particular,
DNSHostName_s and ms_Mcs_AdmPwdExpirationTime_s remain
output aliases for workbook compatibility, but inputs use the new unsuffixed
LI columns. Users/gMSAs share the users table as before.

Numeric AD FILETIME strings in pwdLastSet, lastLogonTimestamp, accountExpires,
and LAPS expiration are converted from 100-nanosecond ticks since 1601-01-01.
Date-formatted strings are also accepted. Zero pwdLastSet/logon/LAPS values
produce null dates; accountExpires retains the upstream never-expire sentinels.
The original 24-hour audit/computer/group and 30-day user lookback windows,
latest-record selection, derived security flags, and output names are retained.
Empty optional LAPS/gMSA input fields receive the upstream descriptive defaults.

Only existing functions with these exact _LI aliases are updated in place,
including functions whose saved-search resource names are GUIDs. Missing _LI
functions are created using their aliases as resource names. Older functions
without the suffix and other workspace functions are left unchanged.
Update workbooks/rules explicitly to call the _LI aliases when ready to switch.
Collect data in the LI tables before relying on those workbook/rule results.

Use the PowerShell deployment script for automatic identity/function discovery.
If deploying main.json directly, supply collectorVmPrincipalId and the complete
savedSearchNames mapping yourself; the template alone cannot discover aliases.
Deployments create or update the targeted _LI saved searches. The ARM resource
omits the REST API's etag field because the ARM template parser rejects it.

After deployment, call each alias in Logs, for example VASWUsersParser_LI().
The deployment outputs also include functionAliases. The collector VM does not
need saved-search write permission. Source attribution and the full upstream MIT
license are embedded in main.json metadata; no separate functions template or
license file is required.

2. Run on the collector Azure VM
-----------------------
On the Windows Azure VM specified in collectorVmResourceId, use Windows PowerShell
5.1 or PowerShell 7 with compatible RSAT ActiveDirectory and Az.Accounts modules.
The VM needs AD DNS resolution and network connectivity to the configured DCs.
Run under a domain account/gMSA with permission to query AD and read the CSV.
The managed identity is for the Azure upload only; it does not grant AD access.
Enable HTTPS/TLS 1.2+ access to Microsoft Entra ID and the ingestion endpoint.
The Azure Instance Metadata Service (IMDS) at 169.254.169.254 must be reachable
directly from the VM; bypass any proxy for that address.

Create C:\VASW\domainlist.csv:

  dc,isLAPSDeployed
  dc01.example.com,1

isLAPSDeployed controls collection of the legacy LAPS expiration attribute, not
passwords. Use 0 where the legacy LAPS schema is unavailable.

The collector automatically calls Connect-AzAccount -Identity using the VM's
system-assigned identity on every run. It disables context autosave for the process
and uses the returned managed-identity context for every token request. It does
not reuse a cached user login or fall back to another authentication method.
No separate login step or authentication wrapper is needed for scheduled tasks.
Only the separate deployment script uses the deployment administrator's login.

  .\ADObjectsToALA_Vm_v2.ps1 -DomainList C:\VASW\domainlist.csv -LogsIngestionEndpoint 'https://<host>.ingest.monitor.azure.com' -DcrImmutableId 'dcr-<32-hex-digits>'

Optional: -AdminAuditGroup 'Domain Admins' -PawAuditGroup 'PAWComputers'
          -PawAudit $false -AdminAudit $false

For Task Scheduler, choose the domain account/gMSA with AD read permissions,
allow unattended execution, and configure the action on this Azure VM:
  Program: C:\Program Files\PowerShell\7\pwsh.exe
  Arguments: -NoProfile -NonInteractive -File "C:\VASW\ADObjectsToALA_Vm_v2.ps1" -DomainList "C:\VASW\domainlist.csv" -LogsIngestionEndpoint "https://<host>.ingest.monitor.azure.com" -DcrImmutableId "dcr-<32-hex-digits>"
Use your installed PowerShell executable and script location. No credentials
for Azure belong in the task arguments. Honor your organization's script-signing
and execution-policy requirements.

Status is written to the information stream. With -UseEventLog it also goes to
the Application log. Create the event source once as administrator using Windows
PowerShell before selecting this option:

  New-EventLog -LogName Application -Source VASWDataToSentinel

3. Schema and behavior changes
------------------------------
New tables:
  VASW_users_LI_CL         Users and gMSAs (same destination as V1).
  VASW_computers_LI_CL     Computers and optional LAPS expiration.
  VASW_groups_LI_CL        Groups.
  VASW_pawaudit_LI_CL      Recursive PAW group membership.
  VASW_adminaudit_LI_CL    Direct admin group membership, as in V1.

Redeploy the ARM template before running the collector with these names. This
creates the LI tables and updates the DCR streams; it does not rename, move data
from, or delete previously deployed tables. Update existing queries accordingly.

AD attribute values retain V1's string conversion (including GUIDs, booleans,
file times, dates, and the gMSA principals field). This is not a date/type cleanup.
TimeGenerated is now an explicit UTC ISO 8601 snapshot timestamp shared by the run.
All gMSA queries explicitly use the DC in the current CSV row.

Column names have NO automatically generated _s/_g/etc. suffixes. Hyphens are
replaced by underscores to satisfy the Logs Ingestion API column name rules:
  msDS-PrincipalName                -> msDS_PrincipalName
  msDS-ManagedPasswordInterval      -> msDS_ManagedPasswordInterval
  ms-Mcs-AdmPwdExpirationTime        -> ms_Mcs_AdmPwdExpirationTime
For groups, the V1 msDSPrincipalName field is now msDS_PrincipalName.
Other names/casing match the outgoing V1 records. Missing optional properties
(Surname on gMSAs, gMSA fields on users, LAPS on non-LAPS computers) remain empty
in the destination table. Adding fields requires matching script/table/DCR changes.

Requests are UTF-8 JSON arrays, including one-record batches. Every collection
uses byte-based batching with a conservative 1,000,000-byte limit. Empty
collections make no requests. Fields above 64,000 UTF-8 bytes and records too
large for a request fail explicitly instead of being silently truncated.
HTTP 408/429/500/502/503/504 responses are retried up to five times, honoring
Retry-After. Other failures terminate the script/job; earlier accepted batches
remain ingested. There is no checkpoint or deduplication: retrying a run (and
potentially retrying a request with an ambiguous server outcome) can duplicate
snapshots. The API's 204 response confirms acceptance, not query visibility.

4. Validate and cut over
------------------------
Allow time for resource and RBAC propagation (RBAC can take up to 30 minutes).
Run the new collector against a test DC and check all enabled tables in Logs;
initial data/schema visibility can take 10-15 minutes.

  union withsource=TableName VASW_users_LI_CL, VASW_computers_LI_CL, VASW_groups_LI_CL, VASW_pawaudit_LI_CL, VASW_adminaudit_LI_CL
  | where TimeGenerated > ago(1h)
  | summarize Rows=count(), LastSnapshot=max(TimeGenerated) by TableName

Queries that access tables directly need the new table AND column names; the
deployed parser aliases preserve the workbook-facing output names. Compare row
counts and representative records with V1 before disabling the old scheduled job.
Parallel operation incurs duplicate ingestion costs across the separate tables.
Old data stays in the old tables until its retention expires; no backfill is done.
If migrating from a legacy shared-key script, rotate any exposed workspace key
and remove it from stored copies/history after coordinating other legacy senders.

Use -ValidateOnly above for Azure ARM validation. Live deployment, AD collection,
and ingestion must be tested in your environment.

References
  https://learn.microsoft.com/azure/azure-monitor/logs/custom-logs-migrate
  https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview
  https://learn.microsoft.com/azure/azure-monitor/fundamentals/service-limits#logs-ingestion-api
  https://learn.microsoft.com/entra/identity/managed-identities-azure-resources/how-to-configure-managed-identities
  https://github.com/dmrellan/Visual-Auditing-Security-Workbook-with-Microsoft-Sentinel/tree/main/02%20Log%20Analytics%20Parser%20functions
