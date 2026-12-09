# Option B: Deploy with Terraform

[← Back to README](../README.md)

Use this option if your team already works with Terraform. For a browser-only deployment, use [Option A: Deploy to Azure](02-DeployToAzure.md). Do not manage the same resources with both options. Read the [prerequisites](01-Prerequisites.md) first.

## A. Prepare your workstation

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

## B. Protect Terraform state

Terraform state records resource information and can contain sensitive provider
attributes. `.gitignore` is not an access-control boundary.

- A local state file is acceptable for an approved isolated pilot, with disk
  encryption, restricted access and a protected backup.
- **Before production**, use your platform team's separate Azure Blob state
  backend with Entra authentication, least-privilege access, locking, versioning
  and recovery controls. Do not create the backend inside this disposable
  deployment's resource group.
- Enable the commented `backend "azurerm" {}` block in
  [terraform/versions.tf](../terraform/versions.tf).
- Copy [terraform/backend.hcl.example](../terraform/backend.hcl.example) to a local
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

## C. Configure settings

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
| `servicenow` | Default null. See [05-ServiceNow.md](05-ServiceNow.md) to enable. |
| `tags` | Optional ownership, billing and environment labels. |

Resource names must meet Azure naming rules and organizational policy. Region,
quota, provider registration and globally unique name availability are checked
by Azure during deployment, not proven by offline tests.

### Pilot without checkpoint storage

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

## D. Initialize, validate and preview

From the `terraform` folder:

```powershell
terraform init
terraform fmt -check -recursive
terraform validate
terraform plan -out="deployment.tfplan"
```

For a remote backend use the initialization command from step B instead of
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

## E. Authorize email and enable processing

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

## Remove the deployment

To remove central resources, first stop senders, drain/review queues and preserve
required audit/checkpoint data.

From the correct Terraform working directory and
backend, run `terraform plan -destroy`, review it, then use an approved
`terraform destroy` procedure. Keep the separate Terraform state backend and
its recovery records protected.

Deletion removes the queue, checkpoint store, workflow and dedicated resource
group; it is not a recovery action for an error.
