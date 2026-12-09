# Preview option: agentless notifications with Event Grid

[← Back to README](../README.md)

> [!WARNING]
> **PREVIEW. Not recommended for production.** This option uses
> *Scheduled Events in Event Grid and Azure Resource Graph*, which Microsoft
> publishes as a preview under the
> [Supplemental Terms of Use for Microsoft Azure Previews](https://azure.microsoft.com/support/legal/preview-supplemental-terms/).
> Microsoft's documentation states that during the preview this delivery method
> is not recommended for production workloads. Use the GA option
> ([02](02-DeployToAzure.md) or [03](03-DeployWithTerraform.md)) for production.

This option sends the same kind of VM disruption email **without installing
anything inside the VMs**. Azure itself publishes each VM's Scheduled Events to
an Event Grid system topic; Event Grid delivers them to a Service Bus queue; a
Logic App emails them.

```text
Opted-in VM (nothing installed inside)
   |  Azure publishes its Scheduled Events (preview feature)
   v
Event Grid system topic (one per subscription)   ...also Azure Resource Graph (history)
   |  filter: event type + chosen statuses; managed identity delivery
   v
Service Bus Standard queue  (duplicate detection, dead-letter queue)
   |
   v
Logic Apps workflow  ->  Microsoft 365 email "[PREVIEW][Azure VM] ..."
```

## Contents

- [GA option compared with this preview option](#ga-option-compared-with-this-preview-option)
- [Why it is not recommended for production](#why-it-is-not-recommended-for-production)
- [Prerequisites](#prerequisites)
- [Step 1. Register the preview features](#step-1-register-the-preview-features)
- [Step 2. Deploy with the button](#step-2-deploy-with-the-button)
- [Step 3. Authorize email and turn on the Logic App](#step-3-authorize-email-and-turn-on-the-logic-app)
- [Step 4. Opt VMs in](#step-4-opt-vms-in)
- [Step 5. Verify end to end](#step-5-verify-end-to-end)
- [Optional: approve an event from outside the VM](#optional-approve-an-event-from-outside-the-vm)
- [Rollback and removal](#rollback-and-removal)
- [Cost](#cost)
- [Troubleshooting](#troubleshooting)
- [What was tested](#what-was-tested)
- [References](#references)

## GA option compared with this preview option

| | **GA option (recommended)** | **Preview option (this guide)** |
|---|---|---|
| Inside each VM | Collector: two SYSTEM scheduled tasks and PowerShell 7 | **Nothing** |
| Per-VM setup | Managed identity, queue role, installer | One VM property (`scheduledEventsPolicy`); no restart |
| Event source | VM-local Scheduled Events API (IMDS), polled by the collector | Azure pushes events to Event Grid |
| Statuses emailed | `Scheduled`, `Started` | `Scheduled`, `Started`, `Completed` by default; `Canceled`, `Advisory` optional |
| History | Local spool on each VM | Azure Resource Graph `maintenanceresources`, across subscriptions |
| Scale sets / availability sets | Per VM | Policy set on the scale set or availability set, same for all members |
| Delivery path | VM → Service Bus → Logic App | Event Grid → Service Bus → Logic App |
| Support | Generally available services | Preview: no SLA, may change without notice |
| ServiceNow | Optional | Not included |
| Deployment options | Deploy to Azure button or Terraform | Deploy to Azure button only |

Both options can run side by side. They use separate resource groups, queues
and Logic Apps.

## Why it is not recommended for production

- **Preview terms.** No SLA and limited support. Previews can change or be
  withdrawn, and Microsoft advises against production use of this delivery
  method during the preview.
- **Contracts can change.** The event schema, the acknowledgement API
  (`2025-10-01-preview`) and its Azure CLI extension are preview. The
  documentation describes the payload `apiVersion` as unused during the
  preview and shows two different event type names; this template filters on
  `Microsoft.ResourceNotifications.MaintenanceResources.ScheduledEventEmitted`,
  the only type Event Grid registers for the topic.
- **Feature flags per subscription.** Every subscription with opted-in VMs
  must register two preview features. Organizations that block preview
  features cannot use it.
- **The real operational risk is a missed or late warning.** If Event Grid,
  the preview publisher or the queue path fails, no email is sent. The template
  alerts on Event Grid delivery failures and dropped events, dead-lettered
  messages and failed Logic App runs, but cannot detect an event that Azure
  never published.
- **Duplicates.** Event Grid may deliver the same event twice. Service Bus
  duplicate detection removes identical redeliveries (same message ID), but
  each status change is a separate email.
- **Set-level policy.** VMs in a scale set or availability set cannot be opted
  in individually.
- **External approval is immature.** In testing, acknowledging an event from
  outside the VM led to a second, unclean reset after the clean restart
  ([details](#optional-approve-an-event-from-outside-the-vm)).

**Security risk is low.** Event Grid delivers with the system topic's managed
identity and the Logic App reads with its own; no keys or connection strings
exist, and Service Bus local authentication is disabled. The one caveat is the
`ScheduledEventContributor` role used to read or **acknowledge** events from
outside a VM: acknowledging lets a disruptive operation start before its
`NotBefore` time. This deployment does not grant that role. If you grant it,
assign it narrowly (specific resource groups, specific operators or tools).

**Recommendation:** keep production on the GA collector. Evaluate this option
in parallel on a pilot, and revisit when the feature is generally available.

## Prerequisites

| Requirement | Why |
|---|---|
| **Owner** or **Contributor + User Access Administrator** on the target resource group | Creates resources and two queue-scoped role assignments. |
| Permission to register preview features in each subscription with opted-in VMs (Contributor or Owner on the subscription) | Step 1. |
| **Virtual Machine Contributor** (or `Microsoft.Compute/virtualMachines/write`) on the VMs | Step 4 opt-in. |
| Microsoft 365 mailbox allowed to send through the Office 365 Outlook connector | Email. |
| Azure CLI 2.75+ and PowerShell 7.4+ on a workstation | Steps 1 and 4. |
| Resource providers `Microsoft.EventGrid`, `Microsoft.ResourceNotifications`, `Microsoft.ServiceBus`, `Microsoft.Logic`, `Microsoft.Web` registered | Usually already registered; `az provider register -n <name>` otherwise. |

Azure allows only **one** `Microsoft.ResourceNotifications.MaintenanceResources`
system topic per subscription. Check whether one exists before deploying:

```powershell
az eventgrid system-topic list --query "[?topicType=='Microsoft.ResourceNotifications.MaintenanceResources'].{name:name, resourceGroup:resourceGroup}" -o table
```

If one is listed, note its name and resource group for step 2. It needs a
**system-assigned managed identity** (`az eventgrid system-topic update -g <rg> -n <name> --identity systemassigned`).

## Step 1. Register the preview features

Run once per subscription that contains VMs you will opt in:

```powershell
az account set --subscription <subscription-id>
az feature register --namespace Microsoft.Compute --name SendScheduledEventsPolicy
az feature register --namespace Microsoft.Maintenance --name ScheduledEventsActivity

# Repeat until both show "Registered" (often immediate, can take longer):
az feature show --namespace Microsoft.Compute --name SendScheduledEventsPolicy --query properties.state -o tsv
az feature show --namespace Microsoft.Maintenance --name ScheduledEventsActivity --query properties.state -o tsv

# Then propagate the registration:
az provider register -n Microsoft.Compute
az provider register -n Microsoft.Maintenance
```

An ARM template cannot register preview features, so this step is manual.

## Step 2. Deploy with the button

[![Deploy to Azure (PREVIEW)](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fgplima89%2FAzureVMMaintenance%2Fmain%2Fdeploy%2Fpreview-eventgrid%2Fazuredeploy.json)

The button opens [deploy/preview-eventgrid/azuredeploy.json](../deploy/preview-eventgrid/azuredeploy.json)
from this repository's `main` branch. Nothing is created until you select
**Create**.

1. **Subscription:** the subscription whose VMs you want to cover. The system
   topic always listens to the subscription you deploy into.
2. **Resource group:** **Create new**, for example `rg-vm-disruption-preview`.
   A dedicated group makes removal a single delete.
3. Fill in the form:

| Form field | What to enter |
|---|---|
| **Location** | Leave the default (the resource group's region). |
| **Name Prefix** | Short name such as `vmdpreview`: 3-20 lowercase letters, digits or hyphens, starting with a letter. |
| **Operations Email** | **Required.** Mailbox or distribution group for the emails and infrastructure alerts. |
| **Notify Event Statuses** | Leave `["Scheduled","Started","Completed"]`. Add `"Canceled"` if you want to know when an announced event will not happen. `"Advisory"` is informational only. |
| **Existing System Topic Name** | Leave blank to create the topic. If the prerequisites check found one, enter its name. |
| **Existing System Topic Resource Group** | Blank, or the existing topic's resource group. |
| **Enable Workflow** | Leave **false**. You turn it on in step 3. |
| **Enable Alerts** | Leave **true**. |
| **Poll Interval Minutes** | Leave `1`. |
| **Tags** | Optional. Every resource also gets `solution=vm-disruption-preview`. |

4. **Review + create**, then **Create**. Deployment took about 70 seconds in testing.

The deployment creates:

| Resource | Name |
|---|---|
| Event Grid system topic (global) with a system-assigned identity, unless you reused one | `<prefix>-scheduled-events` |
| Event subscription to the queue (managed identity delivery, event type and status filters, 30 retries within 24 hours) | `<prefix>-to-queue` |
| Service Bus Standard namespace and queue (duplicate detection 1 day, dead-letter queue) | `<prefix>-<unique>` / `scheduled-events` |
| Queue roles: Data Sender for the topic identity, Data Receiver for the workflow identity | |
| Workflow managed identity | `<prefix>-workflow` |
| Outlook (Office 365) API connection | `<prefix>-outlook` |
| Logic App (Consumption) | `<prefix>-notify` |
| Action group and alerts: Event Grid delivery failures, dropped events, dead letters, workflow failures | `<prefix>-operations`, ... |

When you reuse an existing topic, the event subscription is created in that
topic's resource group by a nested deployment named `<prefix>-event-subscription`.

## Step 3. Authorize email and turn on the Logic App

1. In the deployment's **Outputs**, open `outlookConnectionPortalUrl`.
2. Select **Authorize**, finish the sign-in pop-up and **wait for it to close**,
   then select **Save**. Wait for the success notification.
3. On the connection's **Overview**, confirm **Status** is **Connected**. If it
   still shows an error, the save did not complete; repeat step 2.
4. Open `logicAppPortalUrl` and select **Enable**. Run history shows a short
   successful run every minute.

## Step 4. Opt VMs in

The opt-in sets one VM property. It does **not** restart the VM (verified by
comparing the guest's boot time before and after).

Use the helper script from a workstation signed in with Azure CLI:

```powershell
# 1. Checks only: sign-in, subscription, preview features, Compute API version.
.\scripts\Set-VmScheduledEventsPolicy.ps1 -ResourceGroupName <vm-resource-group> -CheckOnly

# 2. See what would change (reads each VM, changes nothing).
.\scripts\Set-VmScheduledEventsPolicy.ps1 -ResourceGroupName <vm-resource-group> -WhatIf

# 3. Opt in (asks for confirmation; add -Confirm:$false for automation).
.\scripts\Set-VmScheduledEventsPolicy.ps1 -ResourceGroupName <vm-resource-group>
```

Other ways to choose VMs:

```powershell
.\scripts\Set-VmScheduledEventsPolicy.ps1 -ResourceId <vm-resource-id>, <vm-resource-id>
.\scripts\Set-VmScheduledEventsPolicy.ps1 -TagName <tag-name> -TagValue <tag-value> -SubscriptionId <id>, <id>
```

The script:

- Finds VMs with Azure Resource Graph, paging through all results, so it works
  for very large subscriptions.
- Reads each VM, keeps any other `scheduledEventsPolicy` settings, and patches
  only `eventGridAndResourceGraph` with Compute API `2025-04-01`. It then reads
  the VM again to confirm.
- Skips VMs in a scale set or availability set and tells you to set the policy
  on the set itself.
- Updates up to `-ThrottleLimit` VMs in parallel (default 8), retrying
  throttling (429), conflicts (409) and server errors with back-off. It honors
  `Retry-After` and does not retry authorization or validation errors.
- Writes `results.csv`, `results.jsonl` and `summary.json` to a new
  `vm-scheduled-events-policy-<UTC time>` folder under the current directory
  (or `-OutputPath`). These files contain resource names; keep them private.
- Exits with code `1` when any VM failed (`RunStatus: Partial`) and `2` when the
  checks failed.

Equivalent Azure CLI for a single VM:

```powershell
az rest --method patch `
  --url "https://management.azure.com/subscriptions/<subscription-id>/resourceGroups/<vm-resource-group>/providers/Microsoft.Compute/virtualMachines/<vm-name>?api-version=2025-04-01" `
  --body '{\"properties\":{\"scheduledEventsPolicy\":{\"scheduledEventsAdditionalPublishingTargets\":{\"eventGridAndResourceGraph\":{\"enable\":true,\"scheduledEventsApiVersion\":\"2020-07-01\"}}}}}'
```

This simple call replaces the whole `scheduledEventsPolicy` object; the script
preserves other settings such as `userInitiatedReboot`.

For a scale set: `az vmss update -g <rg> -n <vmss> --set scheduledEventsPolicy='{"scheduledEventsAdditionalPublishingTargets":{"eventGridAndResourceGraph":{"enable":true,"scheduledEventsApiVersion":"2020-07-01"}}}'`.
For an availability set, update the availability set with the same
`scheduledEventsPolicy` (Compute API `2025-04-01` or newer).

## Step 5. Verify end to end

**Safe checks (no disruption):**

1. The event subscription's **Provisioning state** is **Succeeded**
   (system topic > **Event Subscriptions**).
2. The Logic App runs every minute and succeeds.
3. The queue shows `0` active and `0` dead-lettered messages.

**Real test on a dedicated test VM (it restarts the VM).** Restart it from the
portal or with `az vm restart -g <rg> -n <test-vm>`. Measured timeline:

| Time after `az vm restart` | What happened (measured, one run) |
|---|---|
| +0:12 | VM provisioning status changes to **Updating** |
| +0:34 | Event visible in Resource Graph as `Scheduled`, `NotBefore` = +15:13 |
| **+0:47** | **`Scheduled` email sent** |
| +15:31 | Event `Started` (18 seconds after `NotBefore`) |
| **+15:56** | **`Started` email sent** |
| +20:04 | Guest restarted cleanly; VM running |
| +20:27 | Event `Completed` in Resource Graph |
| **+20:52** | **`Completed` email sent** |

Then check:

- The mailbox has the `[PREVIEW][Azure VM] ...` emails. The body lists the VM
  resource ID(s), event type and status, `NotBefore` (GMT), who started it,
  the description and both IDs.
- The system topic's **Metrics** show `Matched Events` and `Delivered Events`
  and no `Delivery Failed Events` or `Dropped Events`.
- Azure Resource Graph Explorer shows the event and its latest status:

```kusto
maintenanceresources
| where type =~ 'microsoft.maintenance/scheduledevents'
| project resourceGroup, EventType = tostring(properties.EventType), EventStatus = tostring(properties.EventStatus),
          EventSource = tostring(properties.EventSource), NotBefore = tostring(properties.NotBefore),
          Resources = properties.Resources, EventId = tostring(properties.EventId)
```

> [!NOTE]
> In testing, a user restart of a standalone VM was announced as
> **`Redeploy`**, not `Reboot`. Read the event type as Azure's announced impact
> and do not build logic that expects a specific type for a given action.

## Optional: approve an event from outside the VM

A tool or operator with the `ScheduledEventContributor` role can acknowledge a
pending event, so Azure starts it now instead of waiting for `NotBefore`. This
solution never does that; it is shown here because it is a preview capability
and is useful in demos.

```powershell
az extension add --name maintenance --allow-preview true   # preview extension
az maintenance scheduledevents acknowledge --resource-group <vm-resource-group> `
  --resource-type virtualMachines --resource-name <vm-name> --scheduled-events-id <event-id>
```

The event ID is in the email and in Resource Graph. The extension calls this
REST operation, which you can also use directly:

```powershell
az rest --method post --url "https://management.azure.com/subscriptions/<subscription-id>/resourceGroups/<vm-resource-group>/providers/Microsoft.Compute/virtualMachines/<vm-name>/providers/Microsoft.Maintenance/scheduledevents/<event-id>/acknowledge?api-version=2025-10-01-preview"
```

Approving lets the disruption start immediately. Use it only when the workload
is ready.

> [!CAUTION]
> In our one test of external approval, the VM restarted cleanly about a
> minute after the approval, then had a **second, unclean reset** about nine
> minutes later, before Azure reported the operation finished. No email
> warned about the second interruption. Treat external acknowledgement as
> experimental during the preview, and do not use it on workloads that cannot
> tolerate an extra hard reset. Without approval, the same restart produced a
> single clean restart.

## Rollback and removal

**Opt VMs out** (no restart):

```powershell
.\scripts\Set-VmScheduledEventsPolicy.ps1 -ResourceGroupName <vm-resource-group> -Disable -WhatIf
.\scripts\Set-VmScheduledEventsPolicy.ps1 -ResourceGroupName <vm-resource-group> -Disable
```

**Remove the central resources:** delete the dedicated resource group. If you
reused an existing system topic, also delete the event subscription
`<prefix>-to-queue` from that topic (`az eventgrid system-topic event-subscription delete -g <topic-rg> --system-topic-name <topic> -n <prefix>-to-queue`).

**Optionally unregister the preview features** once no VM uses them:

```powershell
az feature unregister --namespace Microsoft.Compute --name SendScheduledEventsPolicy
az feature unregister --namespace Microsoft.Maintenance --name ScheduledEventsActivity
```

## Cost

At retail list prices when this was tested (check the
[pricing calculator](https://azure.microsoft.com/pricing/calculator/) for your
region and agreement):

- **Service Bus Standard:** monthly base charge of about US$10 per namespace.
- **Logic Apps Consumption:** per action; polling every minute is a few cents
  to about a dollar per month, plus a little per email.
- **Event Grid system topic:** the first 100,000 operations per month are free,
  then a small charge per million operations
  ([Event Grid pricing](https://azure.microsoft.com/pricing/details/event-grid/)).
  Scheduled Events are low-volume (a few messages per event).
- **Alerts:** a small monthly charge per metric alert rule.
- **No per-VM cost** for the opt-in itself.

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| Script preflight: `Preview feature ... NotRegistered` | Do [step 1](#step-1-register-the-preview-features) in that subscription, then rerun with `-CheckOnly`. |
| Script: `Compute API 2025-04-01 not available` | Use a newer `-ApiVersion` the subscription supports, or update Azure CLI and retry. |
| Script: `HTTP 403 ... AuthorizationFailed` | You need `Microsoft.Compute/virtualMachines/write` on the VMs (for example Virtual Machine Contributor). Not retried. |
| Script: VM `Skipped` | The VM is in a scale set or availability set. Set `scheduledEventsPolicy` on the set. |
| Script: `NotFound` | Resource Graph did not return the VM: wrong ID, no read access, or a brand-new VM not indexed yet. |
| Deployment: `Only one system topic is allowed per source` (or a conflict on the system topic) | The subscription already has one. Redeploy with **Existing System Topic Name** and its resource group. |
| Deployment: role assignment `PrincipalNotFound` | Identity replication delay. Wait a minute and redeploy with the same values. |
| No email; system topic metrics show `Dropped Events` or `Delivery Failed Events` | The topic identity lacks **Azure Service Bus Data Sender** on the queue, or the queue was deleted. Check the role on the queue. New roles can take a few minutes. |
| No email; topic metrics show **no** published events | The VM is not opted in (check `scheduledEventsPolicy`), the features are not registered, or no event happened. Confirm with the Resource Graph query. |
| Messages wait in the queue; runs fail at `Email` | Outlook connection not **Connected**: authorize and **Save** again. |
| Messages in the dead-letter queue | A message failed 10 times (for example an unexpected payload). Inspect it with Service Bus Explorer; the run history shows which validation step failed. |
| Two emails for the same status | A retry after a failure between sending the email and completing the message. Expected occasionally. |
| Unexpected event type (for example `Redeploy` for a restart) | Azure chose that impact type. The email reports it as announced. |
| VM restarted twice after an external acknowledgement | Observed once in testing (preview behavior). Avoid external acknowledgement on sensitive workloads; report it to Microsoft support with the event ID. |

## What was tested

Tested live in a demo subscription (Canada Central) in December 2026:

- Deploy to Azure template: what-if (14 resources), deployment in about 70
  seconds, managed identity delivery from the system topic to the queue.
- A second deployment that reuses the existing system topic (nested
  deployment), and its delivery to a second queue. Creating a second system
  topic for the same subscription was rejected with *"Only one system topic is
  allowed per source"*.
- The opt-in script: `-CheckOnly`, `-WhatIf` (by resource group, ID, tag and
  subscription), a real opt-in, and the confirmation read. The guest boot time
  did not change, so the opt-in does not restart the VM.
- A real user restart without approval: `Scheduled`, `Started` and
  `Completed` emails (timeline above). Azure announced it as `Redeploy`.
- A real user restart **approved externally** with
  `az maintenance scheduledevents acknowledge` (extension `2.0.0b2`):
  `Scheduled` email +1:06, approval +2:22, `Started` email +3:06, clean guest
  restart +3:18 to +3:41. **Then, at +12:41, the VM had a second, unclean
  reset** (Windows events 41/6008). Azure finished the operation at +13:26 and
  the `Completed` email arrived at +14:25. This was observed once and was not
  retested. See [the warning](#optional-approve-an-event-from-outside-the-vm).
- Event Grid metrics (published, matched, delivered) and Service Bus duplicate
  detection settings; no delivery failures or dead letters occurred.

Not tested live: scale sets, availability sets, `Canceled`/`Advisory` events,
platform-initiated maintenance, and multi-subscription opt-in. The script's
paging and retry logic was exercised against a small subscription only.

## References

- [Scheduled Events in Event Grid (preview)](https://learn.microsoft.com/azure/virtual-machines/scheduled-events-event-grid)
- [Scheduled Events in Azure Resource Graph (preview)](https://learn.microsoft.com/azure/virtual-machines/scheduled-events-resource-graph)
- [Scheduled Events overview](https://learn.microsoft.com/azure/virtual-machines/scheduled-events-overview)
- [Event Grid system topics](https://learn.microsoft.com/azure/event-grid/system-topics)
- [Service Bus as an Event Grid handler](https://learn.microsoft.com/azure/event-grid/handler-service-bus)
- [Event Grid delivery with managed identity](https://learn.microsoft.com/azure/event-grid/managed-service-identity)
- [Virtual Machines REST API: scheduledEventsPolicy](https://learn.microsoft.com/rest/api/compute/virtual-machines/create-or-update#scheduledeventspolicy)
- [Azure CLI: az maintenance scheduledevents](https://learn.microsoft.com/cli/azure/maintenance/scheduledevents)
- [Supplemental Terms of Use for Microsoft Azure Previews](https://azure.microsoft.com/support/legal/preview-supplemental-terms/)
