# Large-scale deployment guide

[← Back to README](../README.md)

## 1. Start here

This guide explains how to roll out the VM disruption collector to hundreds or
thousands of Azure Windows servers without signing in to every server.

It is a planning and operations guide, not an additional deployment script.
The [README](../README.md) and its linked guides contain the detailed setup
commands, parameters and troubleshooting instructions. Use this guide to decide
**who deploys what, which
tool to use, how many servers to target at a time, and how to confirm success**.

The examples are illustrative customer scenarios, not claims about actual
customers or tested capacity.

> **Recommended starting point:** use the server-management tool your operations
> team already trusts. If there is no existing tool, Azure Custom Script Extension
> is a practical option for Azure VMs. Introduce Azure Automation only if its
> scheduling, approvals or reporting will provide useful ongoing value.

### Two different things need to scale

| Area | Plain-language explanation |
|---|---|
| Installing the collector | Delivering the files and creating two scheduled tasks on many servers. |
| Processing notifications | Making sure the central queue, Logic App, mailbox and ServiceNow can handle a maintenance wave. |

Installing on 500 servers successfully does **not** prove that the notification
pipeline can process 500 simultaneous warnings quickly enough. Check both.

The design in this repository uses generally available features, Service Bus
Standard, Logic Apps Consumption, and authenticated public endpoints. If your
organization requires private endpoints, the design must be reviewed before
deployment; this guide does not remove that limitation.

## 2. Choose a deployment method

| Your situation | Suggested method | Why it fits |
|---|---|---|
| Azure VMs, with no established software-deployment platform | Azure Custom Script Extension | Uses the Azure VM Agent to download the package and run the installer. No interactive sign-in to each VM is needed. |
| Servers already managed by Configuration Manager | Configuration Manager application/package deployment | Reuses existing device collections, content distribution, approvals and reporting. |
| An operations team already uses Azure Automation | Automation runbook coordinating Azure Run Command or extensions | Provides a repeatable, centrally tracked installation process. |
| An established Ansible or PowerShell deployment process exists | Reuse that process with controlled parallelism | Avoids introducing another management platform just for this collector. |
| New servers are created frequently | Add installation to the approved provisioning process | Prevents newly created VMs from being missed. |
| The organization primarily uses Intune | Use a supported server-management option above | Production Windows Server enrollment is not supported by Intune; do not assume normal Intune Win32 app deployment applies. |

**Important Intune distinction:** a server appearing in Microsoft Defender or
receiving certain security settings through an integrated management experience
does not make it an Intune-enrolled Windows client with general application
deployment support. Windows Server Insider enrollment is preview and is outside
this production solution.

## 3. Prepare once, then reuse

### A. Assign responsibilities

One person can fill several roles in a smaller organization.

| Owner | Responsibility |
|---|---|
| Azure platform administrator | Deploy central resources, approve permissions and network access. |
| Windows/server administrator | Install PowerShell and the collector, manage rollout groups and task health. |
| Messaging/ServiceNow administrator | Authorize the sender account, configure ticket permissions, check service limits. |
| Operations team | Receive warnings, investigate delivery failures and maintain the solution. |
| Application owner | Approve the rollout timing and confirm that the pilot does not affect the application. |

Name an owner for failed installations and an owner for failed notifications.
These are different problems and may need different teams.

### B. Prepare the central notification service

Use either the [Deploy to Azure button](02-DeployToAzure.md) or the
[Terraform instructions](03-DeployWithTerraform.md). Both create the same central
resources and workflow.

Before deploying widely:

1. Deploy one central queue/workflow deployment for the pilot.
2. Authorize the Microsoft 365 connection.
3. Configure and test ServiceNow only if it is required.
4. Enable the workflow after its connections are ready.
5. Test the separate Azure Monitor alert-email path.
6. Confirm who will investigate failed workflow runs and dead-letter messages.

Do not deploy a Logic App or Service Bus namespace per VM. Many VMs share a
central deployment, with additional separate deployments added when justified
by load, customer boundaries or operational ownership.

### C. Create a versioned installation package

Package these existing files together:

- [Install-VmDisruptionMonitor.ps1](../scripts/Install-VmDisruptionMonitor.ps1)
- [Start-VmDisruptionMonitor.ps1](../scripts/Start-VmDisruptionMonitor.ps1)
- [VmDisruption.psm1](../scripts/VmDisruption.psm1)

Use an identifiable release name, for example `VM-disruption-collector-1.1`.
Keep an approved previous release for rollback. The scripts do not currently
report a built-in release number, so your deployment tool should track the
package version and, where useful, file checksums.

Place the package in your approved software repository, Configuration Manager
distribution point, or protected Azure Storage location. Avoid a changeable
"latest" download when deploying production: everyone in a rollout wave should
receive the same reviewed files.

If using Azure Storage, prefer identity-based read access to a dedicated package
container. Package-download permissions are separate from Service Bus send
permissions. Do not make the container publicly readable for convenience.

### D. Prepare the servers and their identities

Each target needs:

- A supported Windows Server version and approved **64-bit PowerShell 7.4+**,
  kept on a supported patch. Built-in Windows PowerShell 5.1 is not enough.
- An enabled system-assigned managed identity.
- Permission for that identity to send to its assigned queue.
- Access to Azure's VM-local metadata endpoint and the selected Service Bus
  HTTPS endpoint.
- Permission to download the installation package.
- An approved local administrator/SYSTEM deployment context.

Handle PowerShell installation as a prerequisite, not as an assumption that all
servers already meet. Follow normal software-installation and restart policies.
Do not place Azure tokens, Service Bus keys or ServiceNow passwords in the package.

For a small pilot, listing VM identities directly is convenient (the **Vm Sender
Principal Ids** form field, or Terraform's `vm_sender_principal_ids`).
For a large estate, avoid thousands of individual role assignments:

1. Have the identity team create and maintain an appropriate Entra security group.
2. Add the target VM managed identity service principals to that group.
3. Enter the group's object ID (**Sender Group Principal Id** in the form, or
   Terraform's `sender_group_principal_id`) so the group receives queue-scoped
   send permission.
4. Allow for identity/group authorization caching and verify actual sends before
   expanding the rollout. Changes can take hours to appear.

The supplied deployment can grant the group's permission, but it does not create
the group or maintain membership. Enabling identities and joining groups also
requires an approved process; installing the files alone does not do either.

### E. Keep a deployment list

A spreadsheet or your existing asset-management system is enough to start.

| Record for each server | Example |
|---|---|
| VM resource identity, including subscription | Subscription A / production / server-001 |
| Application and support owner | Finance / Windows Operations |
| Deployment group | Pilot, wave 1, wave 2 |
| Assigned namespace and queue | finance-events / vm-disruptions |
| Package release | Collector 1.1 |
| Installation status | Pending / installed / failed / deferred |
| Collector health check | Tasks running and recent status files |
| Notification validation | Test delivered, or covered by an approved representative test |

Keep the authoritative target count. "450 succeeded" is not a complete report if
500 were in scope and the other 50 have disappeared from the dashboard.

## 4. Deploy in waves, with limited parallel work

**Parallel** means several installations run at the same time. It does not mean
every VM must be changed at once.

An example for **500 servers**:

| Wave | Servers in this wave | Total reached | Next step |
|---|---:|---:|---|
| Pilot | 5 | 5 | Confirm installation, task health and test delivery. |
| Early adoption | 25 | 30 | Include different server builds, networks and applications. |
| Broader validation | 70 | 100 | Check failures, alerts and support-team readiness. |
| Production wave 1 | 100 | 200 | Continue only if acceptance checks pass. |
| Production wave 2 | 100 | 300 | Review issues before proceeding. |
| Production wave 3 | 100 | 400 | Repeat the same checks. |
| Production wave 4 | 100 | 500 | Reconcile every target, including deferred servers. |

Within a 100-server wave, an initial setting of **10-20 concurrent installations**
is a reasonable experiment, not a Microsoft quota or a tested guarantee. Raise
or lower it based on observed results and your deployment platform's limits.

For example, with 20 concurrent slots, new installations start as earlier ones
finish until the 100-server wave is complete. Hundreds can be rolled out without
hundreds of administrators or an uncontrolled burst of requests.

Operational rules:

- Observe the pilot through a normal operating period, such as a business day,
  if your change process allows it. That is an observation example, not a guarantee.
- Stop expanding when package, permission or network failures suggest a common
  problem. Fix the cause before retrying only the failed targets.
- Respect API throttling and `Retry-After`; do not launch an unlimited parallel
  loop across every subscription.
- Retry transient failures in a controlled way. Wrong identity/permissions
  require correction, not hundreds of immediate retries.
- Obtain approval before starting stopped/deallocated VMs. Record them as deferred
  rather than silently calling the deployment complete.

## 5. Example A: 500 Azure servers using Custom Script Extension

**Customer situation:** Windows servers run in several Azure subscriptions, but
there is no existing Configuration Manager or equivalent deployment service.

### Suggested implementation

1. Publish the approved package to protected storage.
2. Select the five pilot VMs from the approved deployment list.
3. Check that the Azure VM Agent and extension operations are healthy.
4. Prepare PowerShell 7, VM identities, package access and queue send permissions.
5. Use your platform team's Azure deployment process to apply/update the Windows
   Custom Script Extension to the selected VMs.
6. Have the extension download the package and explicitly launch the existing
   installer with **64-bit `pwsh.exe`**, the assigned `ServiceBusNamespace`,
   `QueueName`, and the `Start` switch.
7. Collect each VM's deployment result, then perform the acceptance checks below.
8. Repeat for the next approved wave with bounded concurrency.

### What the extension should and should not do

The extension's job is to **install the collector and exit**. The two Windows
scheduled tasks keep collecting and sending afterward.

Do not run the collector's endless monitoring loop directly inside the extension:
Custom Script Extension has a limited execution window. Do not add a VM restart
just to start the collector.

The extension runs as LocalSystem, but do not assume its default command
interpreter is PowerShell 7. Launch `pwsh.exe` explicitly. Follow code-signing and
execution policy; do not bypass them.

Coordinate with whoever already owns Custom Script Extension on the VM. Do not
replace an existing team's configuration without reviewing its purpose. For
upgrades, the extension configuration/re-execution setting must be changed through
the deployment process; uploading new files alone does not rerun an old extension.

**Not included in this repository:** the extension rollout definition, package
publishing, VM selection and wave controller. Your Azure management tool provides
those pieces; the installer and destination parameters are already supplied.

## 6. Example B: 1,000 servers using Azure Automation

**Customer situation:** the operations team wants a scheduled, approved rollout
with a central job history, and already uses Automation Accounts.

### Suggested implementation

Use an Automation runbook as the **coordinator**:

1. Read the approved target list and select the next deployment wave.
2. Use the Automation identity's scoped permissions to request Azure Run Command
   or extension installation on those target VMs.
3. Limit concurrent operations and wait for each operation's result.
4. On each VM, download the approved package and launch the installer in
   PowerShell 7. The local installation must finish and return a result.
5. Record success, failure and deferred status for every target.
6. Stop or require approval if the wave's acceptance criteria are not met.

Azure Run Command relies on the target VM's guest agent; it does not automatically
solve guest-agent or package-download failures. Collect the remote operation's
completion result, not only the fact that its submission was accepted.

### When to use a Hybrid Runbook Worker

A Hybrid Worker is a machine that runs an Automation job on your behalf.
Use one if the coordinator needs access to a private package repository,
on-network systems or dependencies unavailable in the cloud runtime.

- Use the **supported extension-based** Hybrid Runbook Worker, not the retired
  agent-based implementation.
- A job sent to a Hybrid Worker **group runs on one worker**, not automatically
  on every server in the group. The coordinator must still target the servers.
- If using Windows remoting from the worker instead of Azure Run Command, your
  team must separately approve and configure connectivity, authentication and
  permissions. Do not introduce broadly shared local administrator credentials.
- There is no need to make every monitored VM a Hybrid Worker just to run its
  local scheduled tasks.

The Automation coordinator's identity and each monitored VM's runtime identity
have different jobs. Giving the coordinator permission to deploy software does
not give every target VM permission to send notifications.

**Do not keep a runbook running forever to poll every server.** Automation
coordinates installation/checks; the installed local collector performs ongoing
polling. Runbook/job quotas and costs still need review.

**Not included in this repository:** the Automation Account, runbooks, Hybrid
Workers and orchestration permissions. These are deployment options to implement
through your approved automation process, not resources created by this Terraform.

## 7. Example C: an existing Configuration Manager customer

**Customer situation:** the Windows team already distributes applications to its
servers through Configuration Manager.

### Suggested implementation

1. Create a versioned application/package containing the three supplied files.
2. Set approved PowerShell 7 installation as a prerequisite.
3. Configure installation to run with local administrative/SYSTEM rights,
   explicitly invoking 64-bit PowerShell 7 and the existing installer.
4. Supply namespace/queue settings appropriate to the target server collection.
5. Begin with a pilot collection, then broaden assignment through production
   collections using the organization's normal maintenance/change process.
6. Use deployment reports to identify offline, failed and not-yet-evaluated
   servers rather than repeatedly reinstalling the successful ones.

Ask the packaging team to define a detection rule that checks the approved
package/file version or checksums, both scheduled tasks, and the intended
destination settings. A folder merely existing is not sufficient.

Keep **installation detection** separate from **ongoing health**. A task may be
installed but stopped, and a running task may be unable to deliver notifications.
Use compliance/monitoring checks for those conditions.

This is usually easier and cheaper than introducing another deployment platform
where Configuration Manager is already established.

## 8. Example D: an existing script or Ansible deployment process

Use the existing central management process to copy the approved package, invoke
the installer as an administrator/SYSTEM, and capture the outcome on each VM.
The remote execution mechanism must be approved and authenticated.

The important controls are the same:

- Explicitly run PowerShell 7, rather than a default PowerShell 5.1 session.
- Use a fixed target list and bounded parallelism.
- Apply the correct namespace/queue for each group.
- Capture both failed connections and failed installations.
- Re-run only the necessary targets after fixing the cause.
- Do not use shared passwords in a CSV, disable TLS checks, or open unrestricted
  inbound Windows remoting to make deployment easier.

This guide deliberately does not add another bulk-installation script.

## 9. Include new and replacement servers

For frequently created VMs, add the collector to the approved server-provisioning
pipeline. Track enrollment of replacement VMs, not just the original fleet.

For a standard image:

- You can include approved PowerShell and collector installation files.
- Enable/authorize the **actual deployed VM's** managed identity during
  provisioning, then install/start the collector with the correct destination.
- Never bake tokens, notification spool contents, identity GUID assumptions or
  customer-specific secrets into the image.
- Review older images periodically so they do not keep creating outdated agents.

For VM Scale Sets, work with the scale-set owner to update the model/provisioning
process and apply the approved rollout policy to existing instances. Identity
assignment differs by orchestration model; a scale-set identity can be shared by
its instances. Have the platform team map the actual sending principal correctly.
Changing an image or scale-set model can affect workloads: review upgrade and
restart behavior rather than assuming it is nondisruptive.

The supplied Terraform does not enroll VMs, modify scale-set models or configure
an automatic collector rollout.

## 10. Confirm installation and notification delivery

Use two separate acceptance checks.

### Installation acceptance: check every target

- Correct approved files/release are present.
- Both tasks exist: `AzureVmDisruption-Collect` and `AzureVmDisruption-Dispatch`.
- Tasks run as SYSTEM and reference the intended PowerShell 7 installation.
- Namespace and queue match the deployment group.
- Tasks are running and their local status files are recent.
- There are no unresolved collector errors or growing pending-message files.

Local status freshness proves loop activity, not successful delivery. Ask your
existing monitoring/management platform to report these checks centrally; the
collector does not currently upload a fleet inventory or a central heartbeat.

### End-to-end acceptance: verify the route to the team

Use the collector's [synthetic notification mode](04-InstallCollector.md#check-and-send-a-safe-synthetic-test)
to check queue acceptance,
successful workflow processing, mailbox receipt and optional ServiceNow creation.
No actual restart or maintenance is needed.

At minimum, test each different network, identity arrangement and central
destination. For hundreds of VMs, agree whether every VM requires an individual
synthetic test or whether complete installation checks plus representative
end-to-end tests are acceptable.

**Do not trigger hundreds of synthetic tests at once without planning.** Each
can send an email and create a real test incident. Stagger them, tell the support
team, and agree how test incidents will be closed.

A synthetic test does not prove that Azure will announce every future failure.
Its purpose is to validate the notification route.

### Example wave sign-off

| Check | Example acceptance decision |
|---|---|
| Target reconciliation | Every target is marked successful, failed or explicitly deferred. |
| Application impact | No unexplained application impact attributable to installation. |
| Permissions | Intended identities can send; no broad management rights were added for collectors. |
| Delivery | Required representative tests reach the correct mailbox/ServiceNow destination. |
| Backlog and errors | No unexplained growth or unresolved failures. |
| Exceptions | Each failed/deferred VM has an owner and follow-up date. |

Choose actual thresholds with your operations team. Do not copy example numbers
into an SLA without testing.

## 11. Organize larger customers and avoid notification overload

Start with a small number of central deployments. Split them only when testing,
ownership or isolation requirements justify it.

Possible boundaries include production versus nonproduction, geographic regions,
or separate customers/support teams. A separate queue/workflow deployment is
sometimes called a **shard**: one manageable part of the estate.

Important limits of this project:

- One central deployment (button or Terraform) provides one queue and one
  sequential notification workflow. Do not assume one deployment can handle a
  fleet-wide maintenance burst within your desired warning time.
- Adding another stack requires distinct resource names: a separate resource
  group with the button, or a distinct Terraform state location/key. Do not point
  two Terraform stacks at the same state accidentally.
- Assign each VM to one intended destination. Do not install two competing copies
  of these same named tasks to simulate multiple destinations.
- Multiple stacks that share a mailbox or ServiceNow instance still share that
  downstream service's limits.
- This version sends separate messages for VMs, status changes and changed event
  details. It does **not** automatically turn a 1,000-VM maintenance wave into
  one summary email/case.
- Automatic grouping, customer-specific routing and fleet dashboards would be
  additional work; they are not switched on by a setting in this repository.
- The baseline assumes one Entra tenant. For customers in different tenants,
  use separately administered deployments or obtain a reviewed cross-tenant
  architecture; do not assume a group grant makes the current design multitenant.
- Configure Service Health alerts in each monitored subscription. The supplied
  deployment creates that alert only in the central subscription.

Queue depth is useful, but **the age of the oldest waiting warning** matters too.
Ask the monitoring team to add an age check and representative periodic delivery
tests before treating the service as fully operational at large scale.

## 12. Updates, rollback and stopping a rollout

### Updating

1. Review the release and test it offline.
2. If the notification format changes, deploy a compatible central workflow first.
   The current workflow accepts schema 1 and schema 2.
3. Update the pilot package, then follow the same deployment waves.
4. Record the release installed on every server.
5. Keep existing pending notifications; the installer preserves the local spool.

The installer stops/replaces the two named tasks during an update, so collection
has a short interruption. Schedule updates with that in mind.

### If something goes wrong

1. Pause the next rollout wave.
2. Identify whether the problem is the package, identity, network or central
   notification service.
3. Fix a pilot before retrying the affected group.
4. If necessary, redeploy the approved previous collector package after checking
   compatibility with pending messages and the central workflow.
5. Do not automatically roll the central workflow back to a version that rejects
   newer notifications already waiting in the queue.

If collection needs to be paused, use your deployment tool's approved procedure
to **disable and stop** the two scheduled tasks. Stopping alone is temporary:
the existing startup/periodic triggers can start them again. Restore their
enabled state deliberately when resuming.

Do not delete the ProgramData spool or purge the queue to make a deployment
dashboard look healthy. Preserve records, investigate, and follow the
[replay/recovery guidance](07-Operations.md#failed-messages-and-replay).

## 13. Keep ongoing effort and cost reasonable

- Reuse your existing deployment platform where practical.
- Deploy central infrastructure once per justified boundary, not per server.
- Keep steady-state event polling local to each VM.
- Upload warnings/errors selectively rather than every successful local poll.
- Use group-based sender permissions with a managed membership process at scale.
- Stagger health checks and synthetic tests.
- Plan for software repository traffic, Automation job usage, monitoring and
  Microsoft 365/ServiceNow limits, not just queue charges.
- Review failed/deferred enrollment and newly created VMs regularly.
- Keep an owner for access changes, package updates, queue failures and retention.

**Practical first milestone:** five pilot servers, one approved deployment method,
one working notification destination, and a clear per-server results list.
Repeat that proven process in controlled parallel waves.

## References and next steps

- [Project overview and documentation index](../README.md)
- [Install the collector and PowerShell parameters](04-InstallCollector.md)
- [Troubleshooting](09-Troubleshooting.md)
- [Windows Custom Script Extension](https://learn.microsoft.com/azure/virtual-machines/extensions/custom-script-windows)
- [Options for running scripts on Windows Azure VMs](https://learn.microsoft.com/azure/virtual-machines/windows/run-scripts-in-vm)
- [Azure Automation extension-based Hybrid Runbook Workers](https://learn.microsoft.com/azure/automation/automation-hybrid-runbook-worker)
- [How Hybrid Worker jobs are assigned](https://learn.microsoft.com/azure/automation/automation-hrw-run-runbooks)
- [Intune supported operating systems](https://learn.microsoft.com/intune/fundamentals/ref-supported-platforms)
- [Intune platform restrictions and Windows Server enrollment limitations](https://learn.microsoft.com/intune/device-enrollment/create-platform-restrictions)

Confirm current regional availability, quotas and organizational policy with
your Azure administrator before choosing a rollout method. These examples do
not require preview features, and no deployment is performed by this document.
