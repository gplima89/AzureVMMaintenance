# Azure Windows VM disruption notifications

Notify an operations team when Azure announces an upcoming interruption to a
Windows virtual machine (VM). Queue the notification, send Microsoft 365 email,
and optionally create a ServiceNow incident.

**Start with a few pilot VMs.** This project provides a production-oriented
baseline using generally available Azure features. It has offline tests, not
proof of production capacity or a live deployment certification. Validate your
tenant, network, connectors and maintenance-burst volume before rolling it out.

## 1. What this solution does

```text
Each Windows VM
  Collector task -> asks Azure's VM-local Scheduled Events API
                 -> saves a small notification on the VM's disk
  Dispatcher task -> sends saved notifications using the VM's managed identity
                              |
                              v
                   Service Bus Standard queue
                              |
                              v
                   Logic Apps Consumption workflow
                     |                   |
                     v                   v
              Microsoft 365 email   ServiceNow incident (optional)
                     \                   /
                      Table Storage checkpoints (optional; enabled by default)

Central subscription Service Health alert -> operations email directly
Queue/workflow health alerts               -> operations email directly
```

In everyday terms:

1. The VM asks Azure whether a maintenance event has been announced.
2. The collector saves new warnings before attempting delivery.
3. A separate dispatcher sends warnings to a durable central queue.
4. Logic Apps reads a message without deleting it.
5. After the configured notifications succeed, Logic Apps deletes the message.
6. If processing fails, the message becomes available again after its lock
   expires. Repeated failures go to a dead-letter queue for an operator to inspect.

The queue and identity, rather than a Logic App callback URL, are the required
destination configuration on each VM. No Logic App secret or ServiceNow password
is copied to the VMs.

### Coverage and important limits

- VM Scheduled Events include `Freeze`, `Reboot`, `Redeploy`, `Preempt` and
  applicable `Terminate` notifications. Unknown future event types are forwarded
  rather than silently discarded.
- The collector sends both `Scheduled` and `Started` status changes. These are
  different notifications and may create separate emails/incidents. It also
  sends a new content revision when the announced time, event type, description,
  initiator or expected duration changes without a status change.
- It filters group-scoped responses to the local affected VM. Every VM should run
  its own collector; do not assume one VM sees every event in an entire scale set.
- This collector **never acknowledges/approves maintenance**, restarts a VM,
  drains connections, or changes workload configuration.
  It does not expedite user-initiated restarts/redeployments either: unless
  another component approves the event, the operation may wait until `NotBefore`.
- Azure cannot guarantee advance warning of every host failure, power event,
  guest restart or network interruption. Some events are already `Started` when
  first observed. Notices are not an availability guarantee.
- The central workflow polls every minute by default. A 30-second Spot eviction
  notice may reach email/ServiceNow too late. This is notification tooling, not
  automatic workload protection or a real-time safety mechanism.
- Empty results do not prove that the VM is healthy. A stopped collector cannot
  report a new event. Monitor collector health separately.
- VM Insights/diagnostics do not automatically collect Scheduled Events.
- IMDS does not provide a complete historical archive or a guaranteed completion
  event. This implementation does not invent a `Completed` notification when an
  event disappears.
- No preview Event Grid or Resource Graph Scheduled Events integration is used.
- The Scheduled Events API is pinned to GA **2020-07-01**, not preview
  `2024-07-09`. Preview `SpotRebalanceRecommendation` / `Advisory` events are
  not delivered to email/ServiceNow. If unexpectedly returned, they generate
  one local warning per advisory while continuously present (and again after
  a collector restart) without blocking GA events. Other invalid events are
  logged as errors; the rest of the response is still processed before the
  collection cycle reports failure.
- Only the **central subscription's Service Health email alert** is deployed.
  Service Health does not enter the VM queue, does not get converted to a
  ServiceNow incident here, and is not automatically deployed across every
  subscription. Repeat Service Health configuration in other subscriptions.
- Resource Health, administrative Activity Log, and guest-log alert rules are
  complementary work, not automatically provisioned fleet-wide by this stack.
  Section 12 explains those extensions.

### Relationship to Microsoft's Scheduled Events article

The collector follows the article's VM-local endpoint, mandatory `Metadata:true`
header, GA API version, affected-resource filtering and one-second default
polling pause. It is the **notification-only** portion of that pattern, not a
workload preparation/approval/recovery implementation. It does not reproduce
the article's example that automatically approves selected events.

Outgoing notifications include:

| Field | Meaning |
|---|---|
| `description` | Azure's event description, without inventing a description when absent. |
| `eventSource` | Azure's initiator, normally `Platform` or `User`. Different from `source`, which identifies this notification feed. |
| `durationInSeconds` | Expected interruption duration: `-1` means unknown/not applicable, `0` means no predicted availability impact, and positive values are expected seconds, not a recovery guarantee. |
| `earliestImpactUtc` | Normalized UTC `NotBefore`, or null when unavailable/blank after an event starts. |

Missing optional metadata is represented as JSON `null`. A zero duration is
preserved as zero, not treated as missing. Email and ServiceNow descriptions
include these details automatically as part of the structured notification.

## 2. Files

| File/folder | Purpose |
|---|---|
| [LargeScale.md](LargeScale.md) | High/mid-level rollout guide for hundreds or thousands of servers, including deployment-tool choices, parallel waves and acceptance checks. |
| [scripts/Start-VmDisruptionMonitor.ps1](scripts/Start-VmDisruptionMonitor.ps1) | Runs collection, dispatch, preflight or a synthetic test. |
| [scripts/VmDisruption.psm1](scripts/VmDisruption.psm1) | Shared API, spool, identity, retry and logging functions. |
| [scripts/Install-VmDisruptionMonitor.ps1](scripts/Install-VmDisruptionMonitor.ps1) | Installs two Windows scheduled tasks running as SYSTEM. |
| [terraform/](terraform/) | Central Azure infrastructure and workflow definition. |
| [tests/Test-Collector.ps1](tests/Test-Collector.ps1) | Dependency-free offline PowerShell regression tests. |
| [terraform/tests/](terraform/tests/) | Terraform tests with a mocked Azure provider. |
| [queries/Windows-DisruptionSignals.kql](queries/Windows-DisruptionSignals.kql) | Optional reactive guest-log investigation query. |
| [LICENSE](LICENSE) | MIT license. Set the copyright holder to your preferred name if needed. |

The PowerShell files include plain-language function help and comments around
collection, delivery, retries and troubleshooting decisions. From the project
folder, use PowerShell's built-in help without running an installation:

```powershell
Get-Help .\scripts\Start-VmDisruptionMonitor.ps1 -Full
Get-Help .\scripts\Install-VmDisruptionMonitor.ps1 -Full
Import-Module .\scripts\VmDisruption.psm1 -DisableNameChecking
Get-Help Send-SpoolBatch -Full
```

Importing the helper module does not start collection or send notifications.

## 3. Before you begin

### People and permissions

For a first deployment, ask your Azure administrator to help with steps 4-6.
An Azure **subscription** is a billing/access boundary; a **resource group**
contains this deployment's resources; an **Entra tenant** is the identity
directory. A **managed identity** is an Azure-managed login for a VM or workflow,
with no password for you to distribute.

You need:

- Azure public cloud. Central resources and VM identities must belong to the same
  Entra tenant; VMs may be in different subscriptions.
- Supported Windows Server VMs and **64-bit PowerShell 7.4 or newer**, on a
  currently supported PowerShell patch. Built-in Windows PowerShell 5.1 is not
  supported. Start the `pwsh` application, not `powershell.exe`.
- Local administrator rights to install the scheduled tasks and register their
  Windows Event Log source.
- On the deployment workstation: Terraform 1.6+ (1.7+ for mocked tests), Azure CLI,
  PowerShell 7, and access to the Azure public APIs and Terraform registry.
- Deployment rights to create the resource group, Service Bus, Storage, managed
  identity, API connection, workflow and monitoring resources.
- Rights to create Azure role assignments: Contributor alone is **not enough**.
  Use the approved combination of resource-management and Role Based Access
  Control Administrator/User Access Administrator permissions. Do not grant the
  running VM or workflow Owner/Contributor.
- Subscription-level permission for the Service Health rule. Set
  `enable_service_health_alert = false` if that rule will be managed separately.
- A Microsoft 365 account with an Exchange Online mailbox and permission to
  authorize the Outlook connector. It sends mail as the authorized account.
  Use an approved integration account, not an employee's personal account.
- If ServiceNow is enabled: an approved integration account with read/create
  permission on the `incident` table and access to its `correlation_id` field.

Terraform does not create VMs, install PowerShell, enable VM identities, create
Microsoft 365 accounts, or bypass organization policies.

### Network access

This selected low-cost design uses authenticated **public endpoints**:

| Component | Required access |
|---|---|
| VM | Local HTTP `169.254.169.254` for metadata/identity, bypassing proxies; HTTPS 443 to `<namespace>.servicebus.windows.net`. |
| Logic App | HTTPS to Service Bus, Microsoft 365 connector infrastructure, Table Storage when checkpoints are enabled; optionally Key Vault and ServiceNow. |
| Workstation | Azure management/identity endpoints and Terraform/provider download endpoints. |

There is **no inbound listener on the VM**, and no VNet, subnet, peering or private
endpoint is created. A VNet would not make this Standard Service Bus endpoint
private. If your policy requires private connectivity, stop and redesign for
Service Bus Premium and a network-integrated workflow hosting plan.

Do not disable TLS validation. Have your network team approve required outbound
access and any TLS-inspecting proxy configuration for SYSTEM processes.

## 4. Set up a pilot VM's managed identity

Perform this for a small pilot first:

1. Open [Azure portal](https://portal.azure.com), search for **Virtual machines**,
   and select the VM.
2. In its menu, select **Identity**.
3. On **System assigned**, set **Status** to **On**, then select **Save**.
4. Copy the **Object (principal) ID**. This is not the VM resource ID, subscription
   ID, application/client ID, or a user identity.
5. Put that GUID into `vm_sender_principal_ids` in your Terraform settings.

Enabling identity changes the VM's Azure configuration but does not intentionally
restart it. Obtain the workload owner's approval before making any change.

### Identity permissions at fleet scale

Do **not** put hundreds of thousands of individual role assignments in this
Terraform deployment. Azure RBAC has assignment limits, and enormous Terraform
state/refresh operations are difficult to operate.

For large rollouts, have the identity/platform team maintain an **existing Entra
security group** containing the relevant VM managed identity service principals.
Set `sender_group_principal_id` to that group's object ID. Terraform gives the
group queue-scoped **Azure Service Bus Data Sender**, not namespace management
rights. This project does not create the group or manage its membership.

Validate managed-identity group-based access in your environment. Membership and
RBAC changes can be cached for hours (managed identity authorization caches can
take around 24 hours to refresh); an immediate retry does not prove a grant is
incorrect. Shard access by operational boundary. Use individual grants only for
small pilots or where your platform team explicitly manages the assignment budget.

## 5. Deploy the Azure resources with Terraform

### A. Prepare your workstation

Install Azure CLI, Terraform, and PowerShell 7 from your organization's approved
software source. Useful checks:

```powershell
pwsh --version
terraform version
az version
```

Open PowerShell 7 in the project folder. Use a project working copy on an approved
local disk; do not leave Terraform state or customer settings in a broadly shared
or automatically synchronized folder.

Sign in explicitly to the right tenant and subscription:

```powershell
az login --tenant "YOUR-TENANT-GUID"
az account set --subscription "YOUR-CENTRAL-SUBSCRIPTION-GUID"
az account show --query "{subscription:id,tenant:tenantId,name:name}" --output json
```

An administrator should ensure the `Microsoft.ServiceBus`, `Microsoft.Storage`,
`Microsoft.Logic`, `Microsoft.Web`, `Microsoft.ManagedIdentity` and
`Microsoft.Insights` providers are registered. For example:

```powershell
az provider show --namespace Microsoft.ServiceBus --query registrationState --output tsv
# If approved and needed:
az provider register --namespace Microsoft.ServiceBus --wait
```

Azure CLI sign-in and `Connect-AzAccount` are different sessions. This project
uses Azure CLI for workstation login and Terraform's Azure authentication;
collectors use VM managed identity and need neither Az modules nor Azure CLI.

### B. Protect Terraform state

Terraform state records resource information and can contain sensitive provider
attributes. `.gitignore` is not an access-control boundary.

- A local state file is acceptable for an approved isolated pilot, with disk
  encryption, restricted access and a protected backup.
- **Before production**, use your platform team's separate Azure Blob state
  backend with Entra authentication, least-privilege access, locking, versioning
  and recovery controls. Do not create the backend inside this disposable
  deployment's resource group.
- Enable the commented `backend "azurerm" {}` block in
  [terraform/versions.tf](terraform/versions.tf).
- Copy [terraform/backend.hcl.example](terraform/backend.hcl.example) to a local
  settings file and fill in the existing state account/container. The backend
  account and container must already exist. The deployment identity needs
  appropriate Blob data-plane access, normally Storage Blob Data Contributor.
- Initialize with `terraform init -backend-config="backend.hcl"` from the
  `terraform` folder. If migrating existing local state, use
  `terraform init -migrate-state -backend-config="backend.hcl"` and review the
  migration prompt carefully.

The project does not create or populate a remote state backend automatically.
Keep local backend settings, state, saved plans and tfvars out of source control.
Only placeholder examples belong in the repository. Keep real tenant,
subscription, identity, recipient and resource details in private deployment
settings outside this working copy when possible. Backend settings (`*.tfbackend`
and `backend*.hcl`), state, plans and real tfvars are ignored by Git; these
exclusions do not remove a file that has already been committed. Inspect staged
files before pushing, and never force-add private deployment settings.

### C. Configure settings

```powershell
Set-Location .\terraform
Copy-Item .\terraform.tfvars.example .\terraform.tfvars
notepad .\terraform.tfvars
```

Replace every placeholder:

| Variable | What to enter |
|---|---|
| `subscription_id`, `tenant_id` | The central subscription and Entra tenant GUIDs. |
| `resource_group_name` | A new dedicated group, for example `rg-vm-disruption-prod`. |
| `location` | Region such as `eastus2`, with the required connector/services available. |
| `name_prefix` | Short lowercase prefix, for example `vmnotice`. |
| `service_bus_namespace` | Globally unique 6-50 character namespace name. |
| `storage_account_name` | Globally unique 3-24 lowercase alphanumeric name; required when checkpoints are enabled, otherwise may be `null`. |
| `enable_checkpoints` | Default **true**. Set false to omit checkpoint storage and its access grant; retries may resend emails/tickets. |
| `operations_email` | One operations mailbox or distribution-group email address. |
| `vm_sender_principal_ids` | Pilot VM principal GUIDs. Default `[]` grants no VM access. |
| `sender_group_principal_id` | Optional existing Entra security-group object GUID for fleet access; default `null`. |
| `enable_workflow` | Leave **false** during the initial deployment. |
| `queue_name` | Default `vm-disruptions`. |
| `poll_interval_minutes` | Central polling, default 1; raising it saves some calls but delays warnings. |
| `backlog_alert_threshold` | Default 100 active messages; tune after load testing. |
| `enable_service_health_alert` | Default true; affects only the central subscription. |
| `servicenow` | Default null. See section 8 to enable. |
| `tags` | Optional ownership, billing and environment labels. |

Resource names must meet Azure naming rules and organizational policy. Region,
quota, provider registration and globally unique name availability are checked
by Azure during deployment, not proven by offline tests.

#### Pilot without checkpoint storage

If duplicate notifications are acceptable, use:

```hcl
enable_checkpoints   = false
storage_account_name = null
```

This keeps Service Bus Standard and Logic Apps Consumption, but creates **no
checkpoint storage account, table or storage access grant**. The workflow makes
no checkpoint-storage calls. A message is still removed from the queue only
after all enabled notification channels succeed. Service Bus duplicate-send
detection and the VM's local spool remain enabled; they do not prevent repeated
emails when a received message is retried or replayed. A ticket failure can cause
an already successful email to be sent again.

This setting is independent of Terraform's backend. For an approved pilot you
can also keep Terraform state locally, outside synchronized folders, with
restricted access and a protected backup. This mode avoids the checkpoint
Storage networking dependency; it does not bypass policies on Service Bus,
Logic Apps or other resources.

For an existing deployment, **turning checkpoints off plans deletion of the
checkpoint account/table and its role grant**. Export required history and obtain
approval before applying. Leave the default enabled to preserve existing
behavior; resource-address migration blocks preserve the existing checkpoint
resources when upgrading with checkpoints still enabled.

### D. Initialize, validate and preview

From the `terraform` folder:

```powershell
terraform init
terraform fmt -check -recursive
terraform validate
terraform plan -out="deployment.tfplan"
```

For a remote backend use the initialization command from section B instead of
plain `terraform init`. Check each command succeeded before continuing.

**Read the plan.** It should create the named central resources and configured
role assignments. It must not delete existing VMs or unrelated resources.
Saved plans may be sensitive; delete the named local plan file after use.

```powershell
terraform apply "deployment.tfplan"
terraform output
Remove-Item -LiteralPath .\deployment.tfplan
```

This is the step that creates billable Azure resources. No deployment occurs
merely by downloading the code. Keep the provider checksum lock file
`.terraform.lock.hcl` in source control and review provider upgrades deliberately.

### E. Authorize email and enable processing

1. Run `terraform output -raw outlook_connection_portal_url` and open that URL.
2. In the API connection, choose **Edit API connection** if necessary, then
   **Authorize**/**Sign in**, sign in as the approved Microsoft 365 sender, and
   **Save**. Portal labels can vary.
3. Confirm the connection status is **Connected**.
4. Change `enable_workflow = true` in `terraform.tfvars`.
5. Run `terraform validate`, `terraform plan -out="deployment.tfplan"`, review it,
   and run `terraform apply "deployment.tfplan"` again.
6. Open `terraform output -raw logic_app_portal_url` to inspect runs.
7. Test the Azure Monitor Action Group's email action in the portal too. That
   alert email path is independent of the Outlook connector.

Outlook authorization is intentionally manual. Terraform does not automate MFA,
store mailbox passwords, or bypass Conditional Access/admin consent.
An RBAC grant can take time to propagate after `apply`.

## 6. Install the collector on a pilot Windows VM

Copy the `scripts` folder to an approved staging folder on the VM, for example
`C:\Temp\VmDisruption`. Keep all three files together. Open **PowerShell 7 as
Administrator** on that VM, not just on your workstation.

If downloaded files are blocked, verify their source and signatures with your
organization's approved process. Follow your execution policy; do not use
`-ExecutionPolicy Bypass` to defeat policy. In an AllSigned environment, have
your code-signing process sign the scripts and module before installation.

Get the namespace and queue name from the Terraform outputs, then:

```powershell
Set-Location C:\Temp\VmDisruption

# Preview installation changes.
.\Install-VmDisruptionMonitor.ps1 `
    -ServiceBusNamespace "YOUR-NAMESPACE" `
    -QueueName "vm-disruptions" `
    -WhatIf

# Install/update and start the two tasks.
.\Install-VmDisruptionMonitor.ps1 `
    -ServiceBusNamespace "YOUR-NAMESPACE" `
    -QueueName "vm-disruptions" `
    -Start
```

Installation:

- Copies the runner/module into `C:\Program Files\AzureVmDisruptionCollector`.
- Creates `C:\ProgramData\AzureVmDisruptionCollector` for spool/log/status files.
- Restricts these folders to local Administrators and SYSTEM. Use a clean folder;
  review pre-existing explicit child ACLs if reusing a previously created folder.
- Registers the Application Event Log source `AzureVmDisruptionCollector`.
- Creates `AzureVmDisruption-Collect` and `AzureVmDisruption-Dispatch` tasks,
  running as SYSTEM, at startup and on a five-minute restart/check trigger.
- Allows only one running instance of each task; each process also holds a local
  lock. Task restarts and periodic triggers help recover an exited process, not
  a process that is stuck indefinitely.
- Stops existing named tasks before replacing files on an update.
- Does not install a Windows service or change the machine's execution policy.

Without `-Start`, the next periodic trigger (initially about one minute later)
or boot starts the tasks. It is not a permanent disabled installation.

### Check and send a safe synthetic test

```powershell
$runner = "C:\Program Files\AzureVmDisruptionCollector\Start-VmDisruptionMonitor.ps1"

& $runner -Mode Check -ServiceBusNamespace "YOUR-NAMESPACE" -QueueName "vm-disruptions"
& $runner -Mode Test  -ServiceBusNamespace "YOUR-NAMESPACE" -QueueName "vm-disruptions"
```

`Check` calls IMDS for metadata, current Scheduled Events and a managed identity
token; resolves the Service Bus hostname; briefly creates and deletes a unique
write probe in the state directory; and leaves a small role-lock file. It
**does not** enqueue a message, test queue authorization, or prove future disk
space. The first Scheduled Events request in each process allows **130 seconds**
for Azure's documented first-call delay of up to two minutes. After a valid
response, subsequent calls return to a ten-second request timeout. A failed
initial call does not mark the endpoint ready; the normal collection loop logs
the failure and retries, retaining the activation timeout until a valid response.
Use `-Verbose` to see the activation message during a manual run.

Azure documents that notifications can take up to five minutes to become
available after activation. An empty successful response is not proof of full
activation or VM health. The collector keeps polling; it does not sleep for five
minutes or discard events observed during that window.

`Test` writes one synthetic `[TEST]` notification into the spool. The running
dispatcher sends it. You should receive an email and, if enabled, a real
**test incident in ServiceNow**. It does not reboot the VM or request maintenance.

Verify every stage:

1. Both scheduled tasks show **Running**.
2. A spool JSON file becomes `"state":"Sent"` (queue acceptance, not proof of email).
3. A Logic App run succeeds.
4. The mailbox receives `[TEST]`.
5. A ServiceNow test incident exists when configured.
6. Re-running collection against the same event does not keep creating new
   notifications. A new `Test` command intentionally creates a new event ID.
7. Check infrastructure alert delivery and a controlled failure/recovery test.

SYSTEM's proxy/identity context can differ from your administrator session.
Therefore an interactive check alone is not the acceptance test.

## 7. PowerShell parameters and examples

### Installer

| Parameter | Required | Meaning |
|---|---|---|
| `ServiceBusNamespace` | Yes | Namespace **name only**, without `https://` or DNS suffix. |
| `QueueName` | Yes | Existing queue name matching Terraform. |
| `Start` | No | Start both tasks immediately after installation. |
| `WhatIf` | No | Show intended installation without changing tasks/files. |
| `Confirm` | No | Ask before making the installation change. |

### Runner

| Parameter | Required | Meaning/default |
|---|---|---|
| `Mode` | Yes | `Collect`, `Dispatch`, `Check`, or `Test`. |
| `ServiceBusNamespace` | Yes | Configured Service Bus namespace name. |
| `QueueName` | Yes | Configured queue name. |
| `StateDirectory` | No | Default is the machine's common application-data folder plus `AzureVmDisruptionCollector`. Must exist and be writable. |
| `PollSeconds` | No | 1-60, default 1. Local loop delay; not an exact timing guarantee. |
| `MaxSpoolFiles` | No | 100-100000, default 10000 JSON records, including sent markers. |
| `MaxSpoolMB` | No | 10-10240, default 100 MB, including sent markers with conservative headroom. |
| `RunOnce` | No | Perform one collect/dispatch cycle and exit; it is not a dry run. |

The installer uses the default runner settings. For different limits, manage the
scheduled-task arguments through your configuration-management system.

Manual one-cycle examples (first stop the corresponding task to avoid the
single-instance lock):

```powershell
Stop-ScheduledTask -TaskName "AzureVmDisruption-Collect"
& $runner -Mode Collect -ServiceBusNamespace "YOUR-NAMESPACE" `
    -QueueName "vm-disruptions" -RunOnce
Start-ScheduledTask -TaskName "AzureVmDisruption-Collect"

Stop-ScheduledTask -TaskName "AzureVmDisruption-Dispatch"
& $runner -Mode Dispatch -ServiceBusNamespace "YOUR-NAMESPACE" `
    -QueueName "vm-disruptions" -RunOnce
Start-ScheduledTask -TaskName "AzureVmDisruption-Dispatch"
```

Dispatch failures retain the record and schedule another attempt; they are
recorded as warnings even in `RunOnce`. Inspect the pending file/log rather than
treating a normal process exit as proof of delivery.

## 8. Optional ServiceNow integration

This baseline uses ServiceNow's generally available **Table REST API**, not the
managed ServiceNow connector. This avoids putting connector credentials into
Terraform and allows an explicit correlation lookup before creating a case.
Microsoft 365 email still uses its managed connector.

1. Ask the ServiceNow administrator for an approved dedicated integration account.
   Basic authentication over HTTPS must be permitted for that account. If your
   organization requires OAuth, do not enable this option unchanged; adapt it to
   the approved OAuth integration first.
2. Grant the account the minimum read/create permissions for incident fields
   used here, including `correlation_id`, `short_description`, `description` and
   optional `assignment_group`. Test ServiceNow ACLs, domain separation and
   required custom fields in a nonproduction instance first.
3. Create a password secret **separately** in an existing Azure Key Vault through
   the portal or approved secrets process. The vault must use Azure RBAC and be
   reachable by the Consumption workflow through its permitted public endpoint.
   A private-only vault cannot be reached by this design.
4. Uncomment the `servicenow` object in `terraform.tfvars.example`, copy it to
   your actual tfvars file, and set instance URL, username, secret URI, vault
   resource ID, and optional assignment-group **sys_id**, not its display name.
5. Terraform grants the workflow identity `Key Vault Secrets User` at the
   configured vault scope. For stricter isolation, use a dedicated integration
   vault or have your platform team replace this with a secret-scoped grant.
6. Review/apply the Terraform change and send a synthetic notification.

The password is fetched at runtime and hidden in relevant Logic App run-history
inputs/outputs. It is not read by Terraform. Do not paste passwords into tfvars,
source files, shell history, screenshots, issue trackers or this repository.
Administrators who can edit the workflow or access its vault may still be able to
access secrets; secure those permissions and audit changes.

Use a versionless secret URI for normal rotation to the latest version. A
versioned URI pins the password until configuration is updated.

The incident's `correlation_id` is the notification ID. On a retry, the workflow
looks for an existing incident before creating one. It does not update/merge
`Scheduled`, `Started` or same-status content revisions into a single lifecycle
case. A changed schedule/detail set may therefore create another incident.
Configure a ServiceNow-side uniqueness/idempotency rule if duplicate incidents
would be unacceptable; lookup-then-create alone is not an atomic guarantee.

To disable new ticket creation, set `servicenow = null` and review/apply.
Queued messages will then require only email; they are not saved for later ticket
creation once completed. Re-enabling does not backfill old messages.

## 9. Reliability and duplicate behavior

- Schema 2 notification IDs are a SHA-256 hash of normalized VM identity, Azure
  event ID/status/type, earliest-impact time, description, initiator, expected
  duration and test flag. Retries and repeated polls of identical content keep
  the same ID; a changed detail set produces a different ID.
- Poll observation time and `DocumentIncarnation` are excluded from that hash:
  another VM's event or a later poll must not create duplicates. Equivalent
  timestamp representations are normalized to the same UTC value. Previously
  seen identical content remains suppressed while its local sent marker exists,
  including a return to an earlier detail set within that retention period.
- Local writes use a same-directory temporary file and atomic rename.
  This reduces partial-write risk; it is not a guarantee against disk/controller
  failure, host loss or filesystem corruption.
- Pending messages are **never automatically deleted**. A full spool reports an
  error and cannot capture additional events. Restore delivery promptly.
- Sent markers are retained for 14 days and cleaned approximately hourly.
- The queue keeps duplicate-send history for seven days, uses seven-day message
  TTL, and dead-letters expired messages. Long duplicate windows consume broker
  resources; shorten only after reviewing retry/replay policy and load results.
- Receive uses REST **peek-lock**, a five-minute lock, explicit lock renewal
  around downstream calls, and completion only after all enabled channels succeed.
  HTTP actions use the platform's request timeouts; do not assume custom shorter
  per-request timeouts are enforced by Consumption hosting.
- API retries inside the workflow are disabled; redelivery after lock expiry is
  the controlled retry path. After ten delivery attempts, Service Bus dead-letters
  the message. Connector outages can exhaust those attempts quickly: alert on
  failures and investigate, rather than assuming a seven-day retry schedule.
- With `enable_checkpoints = true` (default), a small Table Storage ledger records
  successful email/ticket channels. A ServiceNow outage should not repeatedly
  resend an email already checkpointed.
- With checkpoints disabled, delivery flags reset for each received message.
  Retries/replays can resend successful emails or tickets; the ServiceNow
  correlation lookup remains, but does not guarantee uniqueness.
- The workflow is intentionally sequential per queue. Do not enable multiple
  concurrent receivers or parallel runs against the same queue without redesigning
  checkpoint coordination.
- **Exactly-once email is not guaranteed.** If sending succeeds but checkpointing
  fails (or the connector times out after accepting the mail), a retry can send
  again. SMTP/connector acceptance also does not prove mailbox delivery.
- A delayed `Scheduled` warning remains labeled `Scheduled` with observation and
  earliest-impact UTC timestamps. The email explicitly warns that it may be late;
  timestamps, not the word "Scheduled", determine whether preparation is possible.
- Messages are small structured JSON. No tokens, credentials or arbitrary VM
  properties are deliberately included.
- Authorized senders can submit JSON claiming another VM identity. This is a
  single trusted operations destination, **not an authenticated customer-routing
  boundary**. Before adding customer-specific routing, validate identity/resource
  ownership through a trusted ingestion/routing layer.

REST is used for IMDS, Service Bus receive/send/complete, Table checkpoints, Key
Vault and optional ServiceNow. No Az module or Service Bus SDK is required on
every VM. HTTPS data-plane calls are not repeated ARM inventory scans.

## 10. Monitoring, retention and daily operation

Terraform creates email alerts for:

- Service Bus dead-letter count above zero.
- Active-message backlog above the configured threshold.
- Failed Logic App runs.
- Service Health notices in the central subscription, if enabled.

These are **not** proof of end-to-end health: a disabled workflow with no incoming
messages, a stopped collector, or an undelivered email can be silent.

Operational requirements before broad rollout:

1. Run periodic synthetic notifications and verify mailbox/ticket arrival against
   an agreed time target. Account for the cost and intentional test cases.
2. Monitor queue age as well as depth. This baseline does not deploy an oldest-
   message-age monitor; have your platform team add a read-only queue-peek probe
   using `EnqueuedTimeUtc`, or equivalent approved monitoring.
3. Monitor the two scheduled tasks and stale `Collect.status`/`Dispatch.status`
   files. Their `lastLoopUtc` is process-loop liveness only; dispatcher liveness
   does not prove successful sends.
4. Monitor Application Event Log source `AzureVmDisruptionCollector`, event ID
   **4101**, and the bounded local `Collect.log`/`Dispatch.log` files. Each log
   rotates at about 5 MB with one previous copy.
5. Route these error/warning events using an AMA data collection rule if desired.
   VM Insights alone does not configure this rule.
6. Review Outlook connector authorization/Conditional Access, secret expiry and
   ServiceNow account changes.
7. Review access, alerts, budgets and recovery procedures periodically.

Useful local checks:

```powershell
Get-ScheduledTask -TaskName "AzureVmDisruption-*"
Get-Content "C:\ProgramData\AzureVmDisruptionCollector\Collect.status"
Get-Content "C:\ProgramData\AzureVmDisruptionCollector\Dispatch.status"
Get-Content "C:\ProgramData\AzureVmDisruptionCollector\Dispatch.log" -Tail 30
Get-WinEvent -FilterHashtable @{
    LogName = "Application"
    ProviderName = "AzureVmDisruptionCollector"
    Id = 4101
} -MaxEvents 20
```

### Failed messages and replay

Use the Azure portal's Service Bus Explorer with approved **Data Receiver** or
**Data Owner** data-plane permissions. Inspect the dead-letter subqueue, delivery
count, dead-letter reason and the corresponding failed workflow actions.
VM senders have no receive permission.

Fix the root cause first. Do not purge the dead-letter queue to hide errors.
Replay is deliberately an operator-controlled procedure, not automatic:

- Preserve the JSON notification ID so an enabled checkpoint ledger still
  recognizes completed channels and ServiceNow can look up the same correlation.
  Without checkpoints, replay can resend emails already delivered.
- Service Bus may discard a replay with the same broker `MessageId` inside the
  duplicate-detection window. An approved replay tool can use a **new broker
  MessageId** while preserving the original JSON `notificationId`.
- Replay only selected reviewed messages; remove their dead-letter originals only
  after confirmed requeue/processing. Expect old timestamps and clearly communicate
  that these are delayed notices.
- Never expose queue credentials or grant send/receive permissions to all users.

When enabled, the checkpoint table has no automatic TTL cleanup. Keep entries
beyond your longest pending-message/replay horizon, with at least a 30-day starting retention
policy; extend it if older replays are allowed. Use an approved scheduled
maintenance job to delete only eligible completed records by `UpdatedUtc`.
Do not delete checkpoints for messages that may still be retried/replayed.
Unbounded retention adds cost; premature deletion increases duplicates.

This baseline uses LRS storage when checkpoints are enabled, and one region.
It does not configure cross-region message replication, disaster-recovery failover or zone-redundant
hosting. For this non-mission-critical use case, document accepted loss/downtime
risk and recovery ownership rather than implying unavailable guarantees.

## 11. Scale and cost

The number of enrolled VMs is not the event rate. Each VM polls only its local
metadata service; **only actual event/status notifications leave the VM**.
Token caching and no routine "all clear" uploads avoid fleet-wide central polling.

However, a maintenance wave can generate a large burst:

- This Terraform stack is **one queue/one sequential workflow shard**, not a
  proven receiver for hundreds of thousands of simultaneous messages.
- Each run handles at most 100 messages or ten minutes. Hitting a loop limit is
  surfaced as a failed run instead of silently appearing fully drained; the next
  recurrence can continue. Slow connectors reduce actual throughput substantially.
- Deploy separately named stacks by region/subscription/customer-operational
  boundary and assign each VM to exactly one namespace/queue.
- Load-test representative maintenance bursts, connector throttling and outages
  before deciding shard sizes. Do not simply raise concurrency on one queue.
- Microsoft 365 sending limits and ServiceNow API capacity can dominate the cost
  and delivery time. Fleet-wide grouping/summary notifications are a possible
  future extension; **this version sends one notification per VM/event/status**.

Costs include Service Bus Standard base/operations, Logic Apps triggers/actions,
empty polls, optional Table storage/transactions, metric alerts, optional Key Vault calls,
network egress and third-party licensing. Microsoft 365/ServiceNow licenses are
not included. Storage checkpoints add a small additional service to reduce
duplicate downstream actions.

Savings:

- No Service Bus Premium, dedicated Logic App plan, VNet, ingestion API or SRE
  Agent is provisioned.
- No default per-poll Log Analytics ingestion.
- Only one central queue poller per shard, not one Logic App per VM.
- With checkpoints enabled, email is checkpointed before an optional failing
  ticket call is retried. Disabling checkpoints saves storage transactions but
  can increase duplicate notifications and downstream action costs.
- Start with email only and add ServiceNow after acceptance.
- Increase central poll interval only if the resulting delay is acceptable.
- Use Azure budgets and Cost Analysis; no exact monthly estimate is supplied
  without expected message volume, region, licensing and retention assumptions.

## 12. Complementary alerts and existing Log Analytics

Use Service Health alerts in **each monitored subscription** for service issues,
maintenance and advisories. Azure Service Health alert scopes do not span
arbitrary subscriptions in one rule. Terraform's provided rule covers the
central subscription only and uses Action Group email directly.

Add Resource Health and administrative Activity Log alerts through your existing
monitoring platform for availability changes and restart/power-off/deallocate
operations. These signals can be reactive and must not be presented as guaranteed
advance warnings. Do not create hundreds of thousands of individual alert rules
without a platform-level design review.

For Windows logs, configure an AMA data collection rule to collect selected System
events into your workspace's `Event` table. Example XPath:

```text
System!*[System[(EventID=41 or EventID=1074 or EventID=6006 or EventID=6008)]]
```

Event 1074 describes a requested shutdown/restart; 6006 is event-log service
shutdown; 6008 indicates an unexpected shutdown; Kernel-Power 41 identifies an
unclean restart. Event IDs must be interpreted with their provider and context.
They do not reliably predict arbitrary power/network failures.

Run [queries/Windows-DisruptionSignals.kql](queries/Windows-DisruptionSignals.kql)
in Log Analytics **Logs** after confirming those records are collected. An empty
table/query is not evidence that no disruption occurred.

For collector errors, collect the Application provider/event ID 4101, for example:

```text
Application!*[System[Provider[@Name='AzureVmDisruptionCollector'] and EventID=4101]]
```

No workspace, AMA installation, fleet DCR association, guest-log scheduled-query
alert or SRE Agent is deployed here. Those depend on your existing monitoring
architecture. SRE Agent can be added later for investigation, outside the initial
notification delivery path.

## 13. Troubleshooting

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

## 14. Tests, acceptance and upgrades

Offline tests, from the project root:

```powershell
pwsh -NoProfile -File .\tests\Test-Collector.ps1
terraform -chdir=terraform init -backend=false
terraform -chdir=terraform fmt -check -recursive
terraform -chdir=terraform validate
terraform -chdir=terraform test
```

The Terraform test file declares a **mock provider**. Its simulated `apply` runs
do not authenticate to Azure or create real resources. `terraform init` downloads
the declared provider. `terraform validate` checks Terraform/provider schema, not
live ARM workflow expression validity, connector authorization or data-plane RBAC.

The mocked scenarios cover email-only and ServiceNow configurations, each with
checkpoints enabled and disabled. They also check the supported validation
guards and ensure storage-free workflows contain no checkpoint-storage calls.

A live single-VM pilot was verified on Windows Server 2025 with PowerShell
7.6.11 LTS, Service Bus Standard and Logic Apps Consumption, using email only,
local Terraform state and checkpoints disabled. The same synthetic notification
was traced from the VM spool through queue acceptance, successful email and
message completion actions, and confirmed mailbox receipt. This does **not**
validate live ServiceNow/checkpoint integration, arbitrary tenant policies,
all supported Windows releases, fleet throughput or disaster recovery.

Collector tests use fixtures: no Azure tenant connection, VM changes, Windows
task installation or real emails occur. They cover empty/malformed IMDS results,
local VM filtering, stable IDs/status and content changes, UTC normalization,
optional metadata including zero/unknown duration, activation timeouts,
preview-advisory isolation, legacy spool compatibility, spool limits, delivery,
throttling/backoff, corrupt files and retention.

Before production sign-off, perform the live checks in section 6 plus:

- Correct behavior under Service Bus, Outlook, Table Storage, Key Vault and
  ServiceNow failures; no queue completion before enabled notifications succeed.
- Recovery from process/VM restart and a disk-full scenario on a disposable VM.
- Dead-letter visibility and controlled replay.
- Actual Windows Server task behavior under your execution policy and SYSTEM.
- Representative burst/load testing, including late warnings and connector caps.
- Your backup, disaster-recovery, monitoring, retention and access review.

Do not simulate maintenance by approving real Scheduled Events or restarting a
production VM just to test this collector.

For upgrades, back up state securely, review changes and provider release notes,
run offline tests, update a pilot, then roll out gradually using your approved
configuration-management system. The installer preserves spool state. No
automatic fleet enrollment/upgrade is performed by this project.

### Upgrading from schema 1 to schema 2

1. **Update the central workflow first:** run Terraform validation, review a
   plan and apply the updated workflow. It accepts both schema 1 and schema 2;
   the original workflow accepted only schema 1.
2. Back up the pilot VM's spool securely, then run the updated installer to
   replace the collector files. Existing pending schema 1 records are not
   rewritten or deleted and can still be dispatched.
3. New observations use schema 2, including the three metadata fields above.
   Missing optional values remain null. New content revisions create new emails
   and optional cases rather than overwriting the earlier warning.
4. The ID algorithm changes. An event active during upgrade can produce one new
   schema 2 notification even if its schema 1 notification was already sent.
   This is expected, not evidence that the maintenance happened twice.
5. Complete a synthetic end-to-end test and confirm the new fields in the
   message/email before expanding the rollout.

## 15. Stop or remove the solution

On each VM, stop and unregister only the named tasks:

```powershell
Stop-ScheduledTask -TaskName "AzureVmDisruption-Collect"
Stop-ScheduledTask -TaskName "AzureVmDisruption-Dispatch"
Unregister-ScheduledTask -TaskName "AzureVmDisruption-Collect" -Confirm
Unregister-ScheduledTask -TaskName "AzureVmDisruption-Dispatch" -Confirm
```

Keep the ProgramData spool for review until pending messages are handled.
Remove installed files, logs and the event source only through your approved
cleanup process after retention requirements are met. Remove obsolete sender
group memberships/grants; do not turn off VM identities used by other software.

To remove central resources, first stop senders, drain/review queues and preserve
required audit/checkpoint data. From the correct Terraform working directory and
backend, run `terraform plan -destroy`, review it, then use an approved
`terraform destroy` procedure. Destruction deletes the queue, checkpoint store,
workflow and dedicated resource group; it is not a recovery action for an error.
Keep the separate Terraform state backend and its recovery records protected.

## References

- [Windows Scheduled Events API](https://learn.microsoft.com/azure/virtual-machines/windows/scheduled-events)
- [Scheduled Events overview and warning limitations](https://learn.microsoft.com/azure/virtual-machines/scheduled-events-overview)
- [Service Bus REST send](https://learn.microsoft.com/rest/api/servicebus/send-message-to-queue)
- [Service Bus REST peek-lock](https://learn.microsoft.com/rest/api/servicebus/peek-lock-message-non-destructive-read)
- [Service Bus duplicate detection](https://learn.microsoft.com/azure/service-bus-messaging/duplicate-detection)
- [Logic Apps managed identities](https://learn.microsoft.com/azure/logic-apps/authenticate-with-managed-identity)
- [Office 365 Outlook connector](https://learn.microsoft.com/connectors/office365/)
- [Logic Apps costs](https://learn.microsoft.com/azure/logic-apps/logic-apps-pricing)
- [Service Bus pricing](https://azure.microsoft.com/pricing/details/service-bus/)
- [Collect Windows events with AMA](https://learn.microsoft.com/azure/azure-monitor/vm/data-collection-windows-events)
- [Service Health alerts](https://learn.microsoft.com/azure/service-health/service-health-alert-overview)

## License

MIT. See [LICENSE](LICENSE). No warranties are provided. Azure and third-party
services retain their own service, licensing and support terms.
