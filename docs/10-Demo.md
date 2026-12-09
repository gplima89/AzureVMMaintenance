# Demo guide: show the solution to a client

[← Back to README](../README.md)

A step-by-step runbook for a live, 30-45 minute demonstration. You will show a
**real** Azure Scheduled Event travel from a VM to an email, without any
production impact, plus a safe synthetic test and the automated tests.

Every value in angle brackets, such as `<demo-vm-name>`, is a placeholder.
Replace it with your own value. Do not paste real values into slides you share.

## What you will show

| Part | What the audience sees | Time |
|---|---|---|
| [1. The idea](#part-1-explain-the-idea) | The problem and the architecture | 3 min |
| [2. The Azure side](#part-2-show-the-azure-resources) | Queue, Logic App, alerts and the Deploy to Azure form | 5 min |
| [3. The VM side](#part-3-show-the-collector-on-the-vm) | The two scheduled tasks and a health check | 5 min |
| [4. Synthetic test](#part-4-send-a-safe-synthetic-test) | A labelled test email, with no maintenance | 5 min |
| [5. Real Scheduled Event](#part-5-trigger-a-real-scheduled-event) | A VM restart announced by email ~15 minutes in advance | 20-25 min |
| [6. Resilience and monitoring](#part-6-show-resilience-and-monitoring) | Retries, dead letters, alerts | 5 min |
| [7. Automated tests](#part-7-optional-run-the-automated-tests) | Offline tests running on your laptop | 5 min (optional) |

## Safety rules

- Use a **dedicated demo VM**. Part 5 restarts it. Never use a client's
  production VM.
- Use a demo mailbox you can show on screen. Every step sends real email.
- The solution itself never approves maintenance or restarts a VM. In part 5,
  **you** start the restart; the solution only announces it.
- The Azure portal shows subscription IDs and resource names. Use a demo
  subscription, or check what is on screen before sharing it.
- Do not show Terraform state or `terraform.tfvars` files.

## Before the demo

### One week before: build the demo environment

1. Deploy the central resources with
   [Deploy to Azure](02-DeployToAzure.md) (easiest to show) or
   [Terraform](03-DeployWithTerraform.md).
2. Create or pick a small **Windows Server demo VM** in the same tenant, enable
   its **system-assigned managed identity**, and grant it **Azure Service Bus
   Data Sender** on the queue ([guide](04-InstallCollector.md#set-up-a-pilot-vms-managed-identity)).
   Permissions can take a while to apply, so do this early.
3. [Install the collector](04-InstallCollector.md#install-the-collector-on-a-pilot-windows-vm)
   on the demo VM.
4. Authorize the Outlook connection and enable the Logic App.
5. Make sure you can sign in to the demo VM with **RDP or Azure Bastion**. Some
   steps run inside the VM, and Azure blocks remote Run Command while a restart
   is pending.

You need, on your laptop: Azure CLI signed in to the demo subscription, and
permission to restart the demo VM (for example **Virtual Machine Contributor**
on the VM) and read the central resource group.

### The day before: rehearse

Run parts 4 and 5 once, end to end. Confirm both emails arrive, then let the
demo VM finish restarting. A rehearsal also proves permissions, mailbox rules
and junk-mail filtering behave as expected.

### Thirty minutes before: open your windows

1. **Start the demo VM and enable the Logic App, if needed.** Some
   organizations deallocate idle VMs automatically, and a stopped VM receives no
   Scheduled Events. Start the VM at least **10 minutes** before the demo: the
   collector starts with Windows, but Azure can take a few minutes to begin
   announcing events to a freshly started VM. If you disabled the Logic App to
   save cost, select **Enable** on it.

   ```powershell
   az vm start --subscription $sub -g $vmRg -n $vm
   az vm get-instance-view --subscription $sub -g $vmRg -n $vm `
       --query "instanceView.statuses[?starts_with(code, 'PowerState')].displayStatus" -o tsv
   ```

   (Set the [demo variables](#on-your-laptop-powershell-7) first.) Expected:
   `VM running`.
2. **Azure portal tabs:** the central resource group, the Service Bus queue
   (**Overview**), the Logic App (**Run history**), and the demo VM
   (**Overview** and **Activity log**).
3. **Mailbox** for the operations address, sorted newest first.
4. **RDP/Bastion session** to the demo VM, with **PowerShell 7 as
   Administrator** open (search for `pwsh`, right-click, Run as administrator).
5. **PowerShell 7 on your laptop**, with the demo variables below.

## Demo variables

### On your laptop (PowerShell 7)

Get the namespace and queue from the deployment **Outputs** page (Deploy to
Azure) or `terraform output` (Terraform).

```powershell
$sub       = "<subscription-id>"
$vmRg      = "<demo-vm-resource-group>"
$vm        = "<demo-vm-name>"
$centralRg = "<central-resource-group>"
$namespace = "<service-bus-namespace>"
$queue     = "vm-disruptions"
$logicApp  = "<name-prefix>-notify"

az account set --subscription $sub
az account show --query "{subscription:name, user:user.name}" -o table
```

Two helper commands you will use several times:

```powershell
# Messages waiting in the queue (0 means everything was processed).
function Show-Queue {
    az servicebus queue show --subscription $sub -g $centralRg --namespace-name $namespace `
        --name $queue --query "countDetails.{waiting:activeMessageCount, deadLettered:deadLetterMessageCount}" -o table
}

# The five most recent Logic App runs.
function Show-Runs {
    az rest --method get `
        --url "https://management.azure.com/subscriptions/$sub/resourceGroups/$centralRg/providers/Microsoft.Logic/workflows/$logicApp/runs?api-version=2019-05-01" `
        --query "value[:5].{started:properties.startTime, status:properties.status}" -o table
}
```

### Inside the demo VM (PowerShell 7 as Administrator)

```powershell
$namespace = "<service-bus-namespace>"
$queue     = "vm-disruptions"
$runner    = "C:\Program Files\AzureVmDisruptionCollector\Start-VmDisruptionMonitor.ps1"
$state     = "C:\ProgramData\AzureVmDisruptionCollector"
$imds      = "http://169.254.169.254/metadata/scheduledevents?api-version=2020-07-01"

# What Azure is announcing to this VM right now.
function Show-AzureEvents {
    (Invoke-RestMethod -Headers @{ Metadata = "true" } -NoProxy -Uri $imds).Events |
        Select-Object EventType, EventStatus, EventSource, NotBefore, EventId | Format-Table -AutoSize
}

# Notifications the collector has saved, and whether each was sent.
# Starts is shown in the VM's time zone (UTC on most Azure images).
function Show-Spool {
    Get-ChildItem -LiteralPath $state -Filter *.json | Sort-Object CreationTime | ForEach-Object {
        $record = Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json
        [pscustomobject]@{
            SavedUtc = $_.CreationTimeUtc.ToString("HH:mm:ss")
            Delivery = $record.state
            Event    = "$($record.notification.eventType) / $($record.notification.eventStatus)"
            Test     = $record.notification.isTest
            Starts   = $record.notification.earliestImpactUtc
        }
    } | Format-Table -AutoSize
}
```

## Part 1: Explain the idea

Talking points (show the diagram in the [README](../README.md#what-this-solution-does)):

- Azure announces most planned maintenance **to the VM itself**, through
  Scheduled Events, typically 10-15 minutes ahead. Nobody sees it unless
  something inside the VM is listening.
- A small collector on each VM listens, and a central queue and Logic App turn
  each announcement into an email or a ServiceNow incident.
- Only real announcements leave the VM. No central service scans thousands of
  VMs, which keeps it cheap at scale.
- It uses only generally available Azure services and managed identities: no
  passwords or keys on the VMs.

## Part 2: Show the Azure resources

1. Open the **central resource group** and walk through the resources: Service
   Bus namespace and queue, Logic App, Outlook connection, action group and
   alerts. (Names and purposes: [Deploy to Azure guide](02-DeployToAzure.md#what-the-button-creates).)
2. Open the **README on GitHub** and select **Deploy to Azure** to show the
   form. Point out that nothing is created until **Create**, then close it.
3. Open the **Logic App > Run history**: one short successful run per minute
   while the queue is empty.
4. On your laptop, show the queue is empty:

   ```powershell
   Show-Queue
   ```

   Expected: `waiting 0`, `deadLettered 0`.

## Part 3: Show the collector on the VM

In the demo VM's PowerShell window:

```powershell
# Two always-on tasks: one watches Azure, one delivers notifications.
Get-ScheduledTask -TaskName "AzureVmDisruption-*" | Select-Object TaskName, State

# Each task records when its loop last ran.
Get-Content -LiteralPath "$state\Collect.status", "$state\Dispatch.status"

# Preflight: metadata service, managed identity token, DNS and local disk.
& $runner -Mode Check -ServiceBusNamespace $namespace -QueueName $queue

# Nothing is announced right now.
Show-AzureEvents
```

Expected: both tasks `Running`, recent `lastLoopUtc` values, `Checks passed`,
and no output from `Show-AzureEvents` (nothing is announced).

Talking point: the VM uses its managed identity. There is no key, password or
connection string on this server.

## Part 4: Send a safe synthetic test

This proves the whole route without any maintenance or restart.

In the demo VM:

```powershell
& $runner -Mode Test -ServiceBusNamespace $namespace -QueueName $queue
Start-Sleep -Seconds 10
Show-Spool
```

Expected: `Saved synthetic notification ...`, then a row with `Test True` and
`Delivery Sent`. **Sent means the queue accepted it**; the email comes next.

On your laptop, within about 1-2 minutes:

```powershell
Show-Runs
Show-Queue
```

Expected: a new `Succeeded` run, and the queue back to `waiting 0`.

In the mailbox: **`[TEST] [Azure VM] Reboot / Scheduled - <demo-vm-name>`**.
Open it and show the details: VM, event type, status, times in UTC, and
`isTest: true`.

## Part 5: Trigger a real Scheduled Event

Restarting a VM through Azure creates a **real** Scheduled Event of type
`Reboot`, exactly like platform maintenance. Azure gives at least **15 minutes'
notice** and waits until that time, unless something approves the event. This
solution never approves events, so you have a natural 15-minute window to
show the warning arriving **before** the restart.

What to expect, measured in a rehearsal of this guide:

| Minutes after the restart command | What happens |
|---|---|
| ~0.5 | The VM sees `Reboot / Scheduled`; the collector saves and sends it. |
| ~1-2 | Email **`[Azure VM] Reboot / Scheduled - <demo-vm-name>`** arrives. |
| ~15-16 | The notice period ends. Email **`[Azure VM] Reboot / Started - <demo-vm-name>`** arrives, still before the restart. |
| ~20-21 | Windows restarts; RDP disconnects. |
| ~21-22 | The VM is back; the collector tasks start on their own. |

> **Do not use Run Command, or anything else that needs a VM operation, while
> the restart is pending.** Azure queues it behind the restart, and it then
> blocks further Run Commands until a few minutes after the restart. Use your
> RDP/Bastion session for everything inside the VM.

### 5.1 Start the restart (laptop)

```powershell
az vm restart --subscription $sub -g $vmRg -n $vm --no-wait
```

`--no-wait` returns immediately. The restart stays **pending** for about 15
minutes: the VM's provisioning status shows **Updating**, and its **Activity
log** shows **Restart Virtual Machine** as accepted but not yet succeeded.

### 5.2 Watch Azure announce it (inside the VM)

```powershell
Show-AzureEvents
```

Within about a minute, expected:

```text
EventType EventStatus EventSource NotBefore                     EventId
--------- ----------- ----------- ---------                     -------
Reboot    Scheduled   User        <about 15 minutes from now>   <guid>
```

`EventSource User` means a person started it. Platform maintenance shows
`Platform`; everything else in the flow is identical.

```powershell
Show-Spool
```

Expected: a new row `Reboot / Scheduled`, `Test False`, `Delivery Sent`.

### 5.3 Show the email arrive (mailbox and laptop)

```powershell
Show-Runs
Show-Queue
```

Within about 1-2 minutes: **`[Azure VM] Reboot / Scheduled - <demo-vm-name>`**.
Point out the `earliestImpactUtc` time in the email: that is the warning
window the operations team gets.

### 5.4 Finish: wait, or restart early

**Option A, wait (simplest, most realistic, and the path rehearsed for this
guide).** Keep talking (part 6 fits here). When the `NotBefore` time passes,
the **`Reboot / Started`** email arrives, and Windows restarts a few minutes
later. Your RDP session disconnects; reconnect after 2-3 minutes.

**Option B, restart now (saves about 15 minutes).** In the VM, approve the
event the way a workload-aware application would. **This is a demo-only step**;
the solution never does it. It uses Microsoft's documented Scheduled Events
approval API, but it was not part of this guide's rehearsal, so try it in your
own rehearsal before using it live:

```powershell
$event = (Invoke-RestMethod -Headers @{ Metadata = "true" } -NoProxy -Uri $imds).Events |
    Where-Object { $_.EventType -eq "Reboot" -and $_.EventStatus -eq "Scheduled" -and $_.EventSource -eq "User" } |
    Select-Object -First 1
$body = @{ StartRequests = @(@{ EventId = $event.EventId }) } | ConvertTo-Json -Depth 3
Invoke-RestMethod -Headers @{ Metadata = "true" } -NoProxy -Method Post -Uri $imds -Body $body -ContentType "application/json"
```

Wait for the `Scheduled` email **before** approving, so the audience sees the
warning first. The VM restarts within a minute or two and the RDP session
disconnects.

### 5.5 After the restart

When the VM is back (laptop):

```powershell
az vm get-instance-view --subscription $sub -g $vmRg -n $vm `
    --query "instanceView.statuses[?starts_with(code, 'PowerState')].displayStatus" -o tsv
Show-Runs
```

Reconnect to the VM, open PowerShell 7 as Administrator again, set the
[VM variables](#inside-the-demo-vm-powershell-7-as-administrator) again, then:

```powershell
Get-ScheduledTask -TaskName "AzureVmDisruption-*" | Select-Object TaskName, State
Show-Spool
Show-AzureEvents
```

Expected: both tasks `Running` again on their own (they start with Windows),
no current events, and two new records, both `Sent`:

```text
Delivery Event               Test
-------- -----               ----
Sent     Reboot / Scheduled  False
Sent     Reboot / Started    False
```

With Option A you also received both emails. With Option B, `Reboot / Started`
may be saved just before the restart; notifications are kept on disk and sent
after it, so that email can arrive a few minutes after the VM is back.

## Part 6: Show resilience and monitoring

Use this while waiting in part 5.

- **Nothing is lost if Azure is briefly unreachable.** The VM saves each
  warning to disk before sending, and retries with back-off.
- **Nothing is lost if email fails.** The Logic App deletes a queue message
  only after the email succeeds. Repeated failures go to a **dead-letter**
  queue, which raises an alert. Show **Service Bus queue > Service Bus
  Explorer > Dead-letter**.
- **Alerts:** open the action group and alert rules: dead letters, backlog,
  Logic App failures and Service Health.
- **Honest limits:** Azure cannot announce every failure (for example a sudden
  hardware fault), some events are announced only seconds ahead, and this
  version sends one email per VM and event. See
  [Operations](07-Operations.md) and the
  [coverage limits](../README.md#coverage-and-important-limits).

## Part 7 (optional): Run the automated tests

These run on your laptop, offline. They do not touch Azure.

Prerequisites: PowerShell 7, Git and Terraform 1.7+.

```powershell
git clone https://github.com/gplima89/AzureVMMaintenance.git
Set-Location AzureVMMaintenance

# 27 collector tests: event filtering, retries, duplicates, spool safety.
pwsh -NoProfile -File .\tests\Test-Collector.ps1

# 11 checks on the Deploy to Azure template: safe defaults, no secrets,
# and an exact match with the Terraform workflow.
pwsh -NoProfile -File .\tests\Test-DeployTemplate.ps1

# 4 Terraform scenarios against a mocked Azure provider.
terraform -chdir=terraform init -backend=false
terraform -chdir=terraform test
```

Expected: `Results: 27 passed; 0 failed.`, `Results: 11 passed; 0 failed.` and
`Success! 4 passed, 0 failed.` More detail: [Development](08-Development.md).

## If something goes wrong during the demo

| Symptom | Quick check |
|---|---|
| `Check` fails on the token step | The VM's managed identity is off or still propagating. Use the synthetic part only and explain. |
| Spool row stays `Pending` | `Get-Content "$state\Dispatch.log" -Tail 5`. A 401/403 means the Data Sender permission is missing or still propagating. |
| Queue `waiting` stays above 0 | Logic App disabled or Outlook connection not **Connected**. Check both in the portal. |
| Logic App run `Failed` | Open the run and the failed action; see [Troubleshooting](09-Troubleshooting.md). |
| Run `Succeeded` but no email | Check Junk/Other, and that the run's **Email** step shows `Succeeded` inside the loop. |
| `Show-AzureEvents` stays empty after the restart command | Wait one more minute. Confirm the command targeted the demo VM, and that the VM was started at least 10 minutes earlier. |
| Run Command or the portal says another operation is in progress, or Run Command hangs | Expected while the restart is pending, and for a few minutes after it. Work inside the VM over RDP/Bastion instead. |
| Run Command says the VM must be running | The VM is deallocated, possibly by automatic cost controls. Start it, then wait about 10 minutes. |

## After the demo

- Nothing needs to be undone: the synthetic and restart notifications are
  already delivered, and the solution keeps running.
- To save cost between demos, you can deallocate the demo VM and disable the
  Logic App. Re-enable both before the next demo (see
  [thirty minutes before](#thirty-minutes-before-open-your-windows)).
- If you created a demo environment only for this session, delete its resource
  groups (see [Deploy to Azure: remove](02-DeployToAzure.md#remove-the-deployment)).
- Avoid using `-Mode Test` on production VMs; it sends a real email.
