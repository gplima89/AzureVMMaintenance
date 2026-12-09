# Development, tests and upgrades

[← Back to README](../README.md)

For maintainers: repository layout, tests, regenerating the Deploy to Azure template, and upgrades.

## Repository files

| File/folder | Purpose |
|---|---|
| [README](../README.md) and this `docs/` folder | Project overview and the step-by-step guides listed in the README's documentation index. |
| [06-LargeScale.md](06-LargeScale.md) | High/mid-level rollout guide for hundreds or thousands of servers, including deployment-tool choices, parallel waves and acceptance checks. |
| [scripts/Start-VmDisruptionMonitor.ps1](../scripts/Start-VmDisruptionMonitor.ps1) | Runs collection, dispatch, preflight or a synthetic test. |
| [scripts/VmDisruption.psm1](../scripts/VmDisruption.psm1) | Shared API, spool, identity, retry and logging functions. |
| [scripts/Install-VmDisruptionMonitor.ps1](../scripts/Install-VmDisruptionMonitor.ps1) | Installs two Windows scheduled tasks running as SYSTEM. |
| [terraform/](../terraform/) | Option B: central Azure infrastructure as Terraform. |
| [terraform/modules/workflow_definition/](../terraform/modules/workflow_definition/) | The Logic App workflow, shared by both deployment options. Creates no resources itself. |
| [deploy/azuredeploy.json](../deploy/azuredeploy.json) | Option A: ARM template behind the Deploy to Azure button. **Generated; do not edit by hand.** |
| [tools/Build-AzureDeployTemplate.ps1](../tools/Build-AzureDeployTemplate.ps1) | Maintainer tool that regenerates the ARM template from the shared workflow module. |
| [deploy/preview-eventgrid/azuredeploy.json](../deploy/preview-eventgrid/azuredeploy.json) | **Preview option** ([guide](11-Preview-EventGrid.md)): hand-authored ARM template for the agentless Event Grid path. Not generated and not covered by the GA tests. |
| [scripts/Set-VmScheduledEventsPolicy.ps1](../scripts/Set-VmScheduledEventsPolicy.ps1) | **Preview option:** opts VMs in to or out of Scheduled Events delivery to Event Grid, at scale. |
| [tests/Test-Collector.ps1](../tests/Test-Collector.ps1) | Dependency-free offline PowerShell regression tests. |
| [tests/Test-DeployTemplate.ps1](../tests/Test-DeployTemplate.ps1) | Offline checks that the ARM template is current, safe by default and matches Terraform. |
| [terraform/tests/](../terraform/tests/) | Terraform tests with a mocked Azure provider. |
| [queries/Windows-DisruptionSignals.kql](../queries/Windows-DisruptionSignals.kql) | Optional reactive guest-log investigation query. |
| [LICENSE](../LICENSE) | MIT license. Set the copyright holder to your preferred name if needed. |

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

## Tests, acceptance and upgrades

Offline tests, from the project root:

```powershell
pwsh -NoProfile -File .\tests\Test-Collector.ps1
pwsh -NoProfile -File .\tests\Test-DeployTemplate.ps1
terraform -chdir=terraform init -backend=false
terraform -chdir=terraform fmt -check -recursive
terraform -chdir=terraform validate
terraform -chdir=terraform test
```

`Test-DeployTemplate.ps1` needs Terraform on PATH but no Azure sign-in. It
confirms that the Deploy to Azure template is current with the shared workflow
module, that its defaults are the safe first-deployment values, and that it
requests no passwords, uses only GA API versions and keeps key-based access off.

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

The Deploy to Azure template was deployed five times into a temporary resource
group: email only; with checkpoints; ServiceNow with and without checkpoints
(using an RBAC Key Vault); and the defaults plus the Service Health alert and a
sender permission. Each time, the workflow definition Azure stored was compared
with the Terraform module's rendering for the same values and matched exactly
(ignoring the read-only `evaluatedRecurrence` that Logic Apps adds). An authorized
Outlook connection stayed **Connected** across four redeploys. These runs
validated resource creation, permissions and workflow content only; the test
Logic App stayed disabled, so no live ServiceNow call was made. The
**Sender Group Principal Id** field and the portal form's appearance were not
exercised live.

### Maintaining the Deploy to Azure template

The ARM template is **generated**. Never edit `deploy/azuredeploy.json` by hand.
After changing anything in `terraform/modules/workflow_definition/` or the
generator, run:

```powershell
pwsh -NoProfile -File .\tools\Build-AzureDeployTemplate.ps1
pwsh -NoProfile -File .\tests\Test-DeployTemplate.ps1
```

The generator renders the four workflow variants with Terraform, converts them
to ARM expressions, and refuses to write the template unless evaluating those
expressions reproduces Terraform's output exactly. Commit the module change and
the regenerated template together. The button serves whatever is on `main`, so
publish only tested changes there. Infrastructure settings outside the workflow
(for example queue or alert properties) exist in both `terraform/main.tf` and the
generator; change both, and extend the template test when you do.

Collector tests use fixtures: no Azure tenant connection, VM changes, Windows
task installation or real emails occur. They cover empty/malformed IMDS results,
local VM filtering, stable IDs/status and content changes, UTC normalization,
optional metadata including zero/unknown duration, activation timeouts,
preview-advisory isolation, legacy spool compatibility, spool limits, delivery,
throttling/backoff, corrupt files and retention.

Before production sign-off, perform the live checks in [04-InstallCollector.md](04-InstallCollector.md) plus:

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

1. **Update the central workflow first:** redeploy the form (Option A), or run
   Terraform validation, review a plan and apply the updated workflow (Option B).
   It accepts both schema 1 and schema 2; the original workflow accepted only
   schema 1.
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
