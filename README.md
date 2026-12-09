# Azure Windows VM disruption notifications

Notify an operations team when Azure announces an upcoming interruption to a
Windows virtual machine (VM). Queue the notification, send Microsoft 365 email,
and optionally create a ServiceNow incident.

**Start with a few pilot VMs.** This project provides a production-oriented
baseline using generally available Azure features. It has offline tests, not
proof of production capacity or a live deployment certification. Validate your
tenant, network, connectors and maintenance-burst volume before rolling it out.

## Get started

Pick **one** way to create the central Azure resources. Both create the same
resources and run the same Logic App workflow.

| | **Option A: Deploy to Azure button** | **Option B: Terraform** |
|---|---|---|
| Best for | First deployments, people new to Azure | Teams that already use infrastructure as code |
| You need | A web browser and Azure permissions | Terraform, Azure CLI and PowerShell 7 on a workstation |
| How you fill in settings | A form in the Azure portal | A `terraform.tfvars` file |
| Step-by-step guide | [docs/02-DeployToAzure.md](docs/02-DeployToAzure.md) | [docs/03-DeployWithTerraform.md](docs/03-DeployWithTerraform.md) |

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fgplima89%2FAzureVMMaintenance%2Fmain%2Fdeploy%2Fazuredeploy.json)

The button only opens a form. **Nothing is created until you select Create** on
the form's review page. Do not manage the same resources with both options.

The whole setup, in order:

1. **Check the prerequisites:** permissions, network access, PowerShell 7 and a
   Microsoft 365 sending account. See [docs/01-Prerequisites.md](docs/01-Prerequisites.md).
2. **Enable a managed identity on a few pilot VMs.** See
   [docs/04-InstallCollector.md](docs/04-InstallCollector.md#set-up-a-pilot-vms-managed-identity).
3. **Deploy the central resources** with [Option A](docs/02-DeployToAzure.md) or
   [Option B](docs/03-DeployWithTerraform.md).
4. **Authorize email and turn on the Logic App.** Both guides walk you through it.
5. **Install the collector on each pilot VM and send a safe test notification.**
   See [docs/04-InstallCollector.md](docs/04-InstallCollector.md#install-the-collector-on-a-pilot-windows-vm).

Optional next steps: [create ServiceNow incidents](docs/05-ServiceNow.md), then
[roll out to many servers](docs/06-LargeScale.md).

Neither option creates VMs or installs software on them.

## Preview option: agentless with Event Grid (not recommended for production)

A separate, **preview** option sends the same emails with **nothing installed
inside the VMs**. Azure publishes each opted-in VM's Scheduled Events to an
Event Grid system topic, which delivers them to its own queue and Logic App.

| | GA option (above, recommended) | Preview option |
|---|---|---|
| Inside each VM | Collector (two scheduled tasks) | Nothing; one VM property, no restart |
| Statuses | `Scheduled`, `Started` | `Scheduled`, `Started`, `Completed` (+ optional `Canceled`) |
| History | Per-VM spool | Azure Resource Graph, across subscriptions |
| Support | Generally available services | **Preview**: no SLA, may change |

**Why not for production:** the feature is under preview terms (no SLA,
limited support) and Microsoft advises against production use during the
preview. Its schema, APIs and CLI extension may change, each subscription
needs two preview feature flags, and a missed or late delivery means a missed
warning. Security risk is low (managed identities, no keys); just grant the
optional `ScheduledEventContributor` role narrowly, because it can approve
disruptive events early. Run it in parallel with the GA option on a pilot.

[![Deploy to Azure (PREVIEW)](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fgplima89%2FAzureVMMaintenance%2Fmain%2Fdeploy%2Fpreview-eventgrid%2Fazuredeploy.json)

**PREVIEW button.** Register the preview features first. The full steps,
rollback and troubleshooting are in [docs/11-Preview-EventGrid.md](docs/11-Preview-EventGrid.md).

## What this solution does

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
- No preview Event Grid or Resource Graph Scheduled Events integration is used
  by this GA option. A separate [preview option](docs/11-Preview-EventGrid.md)
  uses it.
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
  [Operations](docs/07-Operations.md#complementary-alerts-and-existing-log-analytics) explains those extensions.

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

## Documentation

The guides in [docs/](docs/) are numbered in the order you will usually need
them. Use **either** 02 or 03, not both.

| # | Guide | Read it when you want to... |
|---|---|---|
| 01 | [Prerequisites](docs/01-Prerequisites.md) | Check permissions, accounts and network access before deploying. |
| 02 | [Option A: Deploy to Azure](docs/02-DeployToAzure.md) | Deploy from a portal form, change settings later, or remove the deployment. |
| 03 | [Option B: Terraform](docs/03-DeployWithTerraform.md) | Deploy, update or remove with Terraform, including state protection. |
| 04 | [Install the collector](docs/04-InstallCollector.md) | Enable VM identities, install the scheduled tasks, run a test, see every PowerShell parameter, or remove the collector. |
| 05 | [ServiceNow integration](docs/05-ServiceNow.md) | Optional: create ServiceNow incidents in addition to email. |
| 06 | [Large-scale rollout](docs/06-LargeScale.md) | Deploy to hundreds or thousands of servers in safe waves. |
| 07 | [Operations](docs/07-Operations.md) | Understand duplicates and retries, monitoring, replaying failed messages, scale, cost and complementary alerts. |
| 08 | [Development, tests and upgrades](docs/08-Development.md) | See the repository layout, run tests, regenerate the Deploy to Azure template, or upgrade. |
| 09 | [Troubleshooting](docs/09-Troubleshooting.md) | Fix an error, from deployment failures to missing emails. |
| 10 | [Demo guide](docs/10-Demo.md) | Show the solution to a client: a safe test and a real Scheduled Event, step by step. |
| 11 | [Preview option: Event Grid](docs/11-Preview-EventGrid.md) | **Preview, not for production.** Evaluate agentless notifications: deploy, opt VMs in, test, roll back. |

## References

- [Windows Scheduled Events API](https://learn.microsoft.com/azure/virtual-machines/windows/scheduled-events)
- [Deploy to Azure button](https://learn.microsoft.com/azure/azure-resource-manager/templates/deploy-to-azure-button)
- [Assign Azure roles in the portal](https://learn.microsoft.com/azure/role-based-access-control/role-assignments-portal)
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
