# Troubleshooting

[← Back to README](../README.md)

Find the symptom, then follow the safe next step. Never disable security controls or delete pending messages to make an error disappear.

| Symptom | Likely cause and safe next step |
|---|---|
| `pwsh` not found / script rejects version | Install approved 64-bit PowerShell 7.4+ and a supported patch; do not run in Windows PowerShell 5.1. |
| Terraform sign-in expired or wrong tenant | Re-run `az login --tenant ...`; select and verify the central subscription. Never paste tokens into source. |
| Terraform role-assignment authorization error | Ask the platform administrator for scoped RBAC-assignment rights. Contributor alone is insufficient. |
| Resource/provider/region policy error | Check Azure Policy, registered providers, regional support and quotas with your administrator. Do not disable policy. |
| Namespace/storage name unavailable | Choose a new globally unique name before first deployment; changing an existing name can replace resources. |
| IMDS timeout or activation errors | First request allows 130 seconds; notifications may take up to five minutes to become available. Subsequent requests use ten seconds. If initial activation fails, the next attempt retains 130 seconds. Check VM-local routing/proxy bypass if failures persist. |
| Preview advisory warning | GA-only behavior: the advisory is not forwarded, but ordinary events continue to be processed. No preview API is enabled. |
| Managed identity HTTP 400/404 | Enable the VM's system-assigned identity; confirm this is an Azure VM and the identity change has propagated. |
| Service Bus HTTP 401/403 | Check the correct VM principal/group has Data Sender on the correct queue, tenant matches, and access has propagated. A 403 can also indicate quotas or message limits. |
| Service Bus 404/410 | Check namespace/queue spelling and whether resources were replaced/deleted. Pending messages remain local. |
| HTTP 429 or 5xx | Throttling/service issue. Dispatcher honors Retry-After and backs off; review quota, burst rate and shard sizing. |
| Proxy/TLS/DNS failure | Check SYSTEM's network/proxy configuration and trusted certificates. Never disable certificate validation. |
| Another process holds a `.lock` file | Stop the corresponding task before running that role manually. The process holds the lock; a leftover empty file alone is harmless. |
| File access denied | Run installer elevated, inspect folder ACLs/endpoint protection and execution policy. Do not grant Everyone write access. |
| Full disk / spool capacity reached | Restore delivery, free approved unrelated space, review sent retention and configured limits. Never delete pending files to make the error disappear. |
| Corrupt spool file | Preserve a copy securely, investigate filesystem/disk health, restore a valid record if available. Corruption deliberately stops dispatch rather than silently dropping a warning. |
| High memory/CPU | Check local record count, stuck processes and spool limits; spread central shards. Do not scan the whole fleet from each VM. |
| Table Storage 403 | Check table-scoped Data Contributor grant and propagation; check storage policies/network access. |
| Workflow `ActionSchemaNotSupported` mentioning `pattern` | Deploy the current workflow templates. Parse JSON does not accept regex schema keywords in this runtime; explicit boolean guards validate the queue lock URL and hexadecimal IDs instead. Updating the workflow does not require reinstalling VM collectors. |
| Successful run, but Email shows Skipped | The final queue-draining iteration may find an empty queue. Inspect the Email action's individual loop repetitions and match the parsed notification ID; a successful empty poll alone does not prove email delivery. |
| Table GET 404 | First lookup for a new notification is expected; workflow accepts only 200/404. Other errors fail processing. |
| Outlook connection invalid | Authorize in portal; check mailbox license, consent, Conditional Access and connector health. |
| Email sent but message retried | With checkpoints disabled, redelivery can resend email by design. Otherwise inspect the checkpoint write and optional ServiceNow action; a send/checkpoint failure window can still cause duplicates. |
| ServiceNow 401/403 or empty lookup despite existing case | Check secret/account, instance URL, table/field ACLs and domain separation. ACL-hidden rows can prevent duplicate detection. |
| ServiceNow creation fails | Check required custom fields, assignment-group sys_id and instance integration policy. Test before production. |
| Key Vault 403 | Verify RBAC authorization mode, correct vault grant, secret URI, and permitted public access from the workflow. |
| Workflow failed at loop limit | Queue burst or slow downstream system exceeded batch budget; review backlog and shard capacity. |
| Queue grows / no email | Check workflow is Enabled, recurrence runs, connector authorization, failures, checkpoints and Service Bus permissions. |
| No events and no failures | May be normal, or the collector/workflow may be stopped. Run a synthetic end-to-end test and inspect task/status freshness. |
| Service Health absent from another subscription | Configure that subscription separately; the supplied rule is central-subscription only. |
| Partial Terraform apply | Keep state, inspect the Azure error, fix the cause, then re-plan. Do not delete the state file or manually recreate resources blindly. |
| Deploy to Azure: `AuthorizationFailed` on `roleAssignments/write` | Your account can create resources but not permissions. Ask for Role Based Access Control Administrator (or User Access Administrator) on the resource group, and on the Key Vault when using ServiceNow. |
| Deploy to Azure: `RequestDisallowedByPolicy` | An Azure Policy blocked a resource or setting. Share the policy name with your administrator; do not try to bypass it. |
| Deploy to Azure: name already taken | Leave **Service Bus Namespace Name** and **Checkpoint Storage Account Name** blank so unique names are generated, or choose new ones. |
| Deploy to Azure: `<prefix>-keyvault-access` failed | Check the **Service Now Key Vault Resource Id** (full ID from the vault's Properties page), that the vault exists, and that you may assign roles on it. |
| Deploy to Azure: second set of resources appeared | A different **Name Prefix** or resource group was used on redeploy. Delete the unintended set; redeploy with the original values. |
| Logic App switched off after a redeploy | **Enable Workflow** was left `false`. Select **Enable** on the Logic App, and set the field to `true` next time. |
| Checkpoints on, workflow fails with Table Storage 403 | Your organization's policy may have disabled public access on the checkpoint Storage account. Redeploy with **Enable Checkpoints** = `false` (duplicates become possible), then delete the unused Storage account. |
