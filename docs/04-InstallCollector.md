# Install the collector on Windows VMs

[← Back to README](../README.md)

Enable each VM's managed identity first; you can do this before deploying the central resources. Install the collector after deploying them with [Deploy to Azure](02-DeployToAzure.md) or [Terraform](03-DeployWithTerraform.md).

## Set up a pilot VM's managed identity

Perform this for a small pilot first:

1. Open [Azure portal](https://portal.azure.com), search for **Virtual machines**,
   and select the VM.
2. In its menu, select **Identity**.
3. On **System assigned**, set **Status** to **On**, then select **Save**.
4. Copy the **Object (principal) ID**. This is not the VM resource ID, subscription
   ID, application/client ID, or a user identity.
5. Give that GUID to the deployment: the **Vm Sender Principal Ids** form field
   (Option A, as a JSON list) or `vm_sender_principal_ids` (Option B). With
   Option A you can instead grant access after deployment; see
   [step 5 of the Deploy to Azure guide](02-DeployToAzure.md#step-5-let-vms-send-to-the-queue).

Enabling identity changes the VM's Azure configuration but does not intentionally
restart it. Obtain the workload owner's approval before making any change.

### Identity permissions at fleet scale

Do **not** put hundreds of thousands of individual role assignments in this
Terraform deployment. Azure RBAC has assignment limits, and enormous Terraform
state/refresh operations are difficult to operate.

For large rollouts, have the identity/platform team maintain an **existing Entra
security group** containing the relevant VM managed identity service principals.
Set the group's object ID in **Sender Group Principal Id** (Option A) or
`sender_group_principal_id` (Option B). The deployment gives the group
queue-scoped **Azure Service Bus Data Sender**, not namespace management rights.
This project does not create the group or manage its membership.

Validate managed-identity group-based access in your environment. Membership and
RBAC changes can be cached for hours (managed identity authorization caches can
take around 24 hours to refresh); an immediate retry does not prove a grant is
incorrect. Shard access by operational boundary. Use individual grants only for
small pilots or where your platform team explicitly manages the assignment budget.

## Install the collector on a pilot Windows VM

Copy the `scripts` folder to an approved staging folder on the VM, for example
`C:\Temp\VmDisruption`. Keep all three files together. Open **PowerShell 7 as
Administrator** on that VM, not just on your workstation.

If downloaded files are blocked, verify their source and signatures with your
organization's approved process. Follow your execution policy; do not use
`-ExecutionPolicy Bypass` to defeat policy. In an AllSigned environment, have
your code-signing process sign the scripts and module before installation.

Get the namespace and queue name from the deployment outputs. Option A: the
deployment's **Outputs** page also shows a ready-made `collectorInstallCommand`.
Option B: `terraform output`. Then:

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

## PowerShell parameters and examples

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

## Remove the collector from a VM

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
