AD inventory - Azure Arc collector
=================================

Files
  ADObjectsToALA_Arc_v2.ps1          Collector for a Windows Arc-enabled server.
  Deploy-ADObjectsToALA_Arc_v2.ps1   Validation and incremental deployment.
  templates\Arc-main.json            One native ARM template for five LI tables,
                                    DCR, Arc identity permissions, and five functions.
  templates\Arc-main.parameters.json Workspace settings and Arc machine resource ID.

The Azure VM scripts/templates are unchanged and remain a separate alternative.
The Arc variant uses platform-specific filenames, not different table or function names.
This variant uses the same VASW_*_LI_CL tables, *_LI function aliases, and default
DCR name vasw-adobjects-LI. Deploying both variants to the same workspace/DCR
updates those shared resources and grants each collector identity DCR access.
It does not delete the other identity's role assignment in Incremental mode.
Choose a different dcrName in the Arc parameters if a separate DCR is preferred.
Avoid running both collectors against the same DCs unless duplicate snapshots
and their ingestion costs are intentional.

1. Prepare the Arc server
-------------------------
Use a Windows server onboarded to Azure Arc with a working Azure Connected
Machine Agent/HIMDS service and a system-assigned managed identity.
The ARM template does not onboard, create, or modify the Arc machine.
User-assigned identities are not used by this collector.

Install the RSAT ActiveDirectory module. Use Windows PowerShell 5.1 or PowerShell
7 with a compatible ActiveDirectory module. Az.Accounts is NOT required on the
collector: it obtains Azure Monitor tokens directly from the local Arc service.

Run the collector/scheduled task as a domain account or gMSA with:
  - AD read permissions, DC connectivity/DNS, and access to the domain CSV.
  - Membership in the local Hybrid Agent Extension Applications group, or the
    local Administrators group, to read the Arc identity challenge file.
Use a new logon/task session after changing group membership. Do not loosen the
agent token directory ACLs or copy challenge secrets into configuration files.
The Arc identity authorizes Azure ingestion only; it does not grant AD access.

The collector uses http://localhost:40342/metadata/identity/oauth2/token with
Metadata: true and audience https://monitor.azure.com/. It handles the HTTP 401
Basic realm challenge, reads the protected agent .key file, and requests a token.
Local requests bypass proxies and refuse redirects. Tokens are cached in memory
and refreshed within five minutes of expiry. Secrets/tokens are not logged.
The request never falls back to a VM identity, user login, or app credentials.
Do not delete the agent's challenge files; their lifecycle belongs to the agent.
Allow the agent's required Azure connectivity and HTTPS to the ingestion endpoint.

2. Deploy from an administrator workstation
-------------------------------------------
Install Az.Accounts and Az.Resources on the deployment host.
Copy templates\Arc-main.parameters.json to templates\Arc-main.local.parameters.json.
Edit only your local copy (ignored by Git): set the workspace name/region and
replace collectorArcResourceId with the actual Arc machine's full resource ID:
  /subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.HybridCompute/machines/<name>
Do not use a Microsoft.Compute/virtualMachines resource ID.

The deployer needs read access to that Arc machine, saved-search read/write,
table/DCR/deployment write access in the workspace resource group, and permission
to assign Monitoring Metrics Publisher at DCR scope. Cross-subscription machines
must be in the same Entra tenant. The script resolves collectorArcPrincipalId
from the Arc resource; no app registration, client secret, or manual principal ID.

From this directory:
  Connect-AzAccount -Tenant <tenant-id>
  .\Deploy-ADObjectsToALA_Arc_v2.ps1 -SubscriptionId <workspace-subscription-id> -ResourceGroupName <workspace-resource-group> -TemplateParameterFile .\templates\Arc-main.local.parameters.json -ValidateOnly
  $outputs = .\Deploy-ADObjectsToALA_Arc_v2.ps1 -SubscriptionId <workspace-subscription-id> -ResourceGroupName <workspace-resource-group> -TemplateParameterFile .\templates\Arc-main.local.parameters.json
  $outputs | Format-List

The script validates before deployment and uses Incremental mode. -ValidateOnly
and -WhatIf make no deployment changes; both perform authenticated read/validation
requests. -WhatIf is not an Azure resource-change preview.
Existing *_LI functions are updated by exact alias; missing ones are created.
Older unsuffixed functions and unrelated saved searches are left untouched.
Duplicate aliases and resource-name conflicts stop deployment explicitly.
Parser output columns, the accountExpires comments, and upstream MIT attribution
are preserved in the Arc template. Invoke functions as VASWUsersParser_LI(), etc.

For private link, supply an existing regional dataCollectionEndpointId and
configure its AMPLS/private DNS/networking separately. Use the DCE's logsIngestion
endpoint rather than the public DCR endpoint output. No DCE is needed for public
ingestion. The workspace must already exist in the deployment resource group.

3. Run the collector on the Arc server
--------------------------------------
Create C:\VASW\domainlist.csv:
  dc,isLAPSDeployed
  dc01.example.com,1

Use 0 if the legacy LAPS expiration attribute is unavailable; no LAPS passwords
are collected. Allow time for role propagation, then run on the Arc server:
  .\ADObjectsToALA_Arc_v2.ps1 -DomainList C:\VASW\domainlist.csv -LogsIngestionEndpoint 'https://<host>.ingest.monitor.azure.com' -DcrImmutableId 'dcr-<32-hex-digits>'

Use the deployment's DcrImmutableId, not its ARM resource ID. Optional parameters
remain -AdminAuditGroup, -PawAuditGroup, -AdminAudit $false, and -PawAudit $false.
For Task Scheduler, run this Arc collector script with the same arguments under
the authorized domain account/gMSA. No Azure login wrapper is needed.
Honor organization script-signing and execution-policy requirements.

For -UseEventLog, create the event source once as administrator in Windows
PowerShell before selecting the option:
  New-EventLog -LogName Application -Source VASWDataToSentinel

Collection/schema behavior is unchanged: users and gMSAs share the users table;
PAW membership is recursive; admin membership is direct. Requests use UTF-8 byte
batching with a 1,000,000-byte budget and reject fields over 64,000 bytes. Transient
HTTP failures are retried up to five times, honoring Retry-After. A rerun may
duplicate accepted snapshots; there is no deduplication or backfill.
Verify all enabled tables and *_LI parsers in Logs before switching workbooks or
scheduled jobs. Local validation is not a live Arc/AD ingestion test.

References
  https://learn.microsoft.com/azure/azure-arc/servers/managed-identity-authentication
  https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview
  https://learn.microsoft.com/azure/azure-monitor/fundamentals/service-limits#logs-ingestion-api
