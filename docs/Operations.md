# Operations: reliability, monitoring, scale and cost

[← Back to README](../README.md)

How the solution behaves day to day, how to monitor it, and how it scales.

## Reliability and duplicate behavior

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

## Monitoring, retention and daily operation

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

## Scale and cost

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

## Complementary alerts and existing Log Analytics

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

Run [queries/Windows-DisruptionSignals.kql](../queries/Windows-DisruptionSignals.kql)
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
