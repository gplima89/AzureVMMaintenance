# Optional ServiceNow integration

[← Back to README](../README.md)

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
4. Option B (Terraform): uncomment the `servicenow` object in
   `terraform.tfvars.example`, copy it to your actual tfvars file, and set
   instance URL, username, secret URI, vault resource ID, and optional
   assignment-group **sys_id**, not its display name.

   Option A (button): fill in these form fields and leave the rest unchanged:

   | Form field | Value |
   |---|---|
   | **Service Now Instance Url** | `https://yourinstance.service-now.com`. Filling this in turns ServiceNow on. |
   | **Service Now Username** | The integration account username. |
   | **Service Now Key Vault Resource Id** | The vault's **Resource ID** from its **Properties** page (starts with `/subscriptions/`). The vault may be in another resource group. |
   | **Service Now Password Secret Name** | The secret's name only, for example `servicenow-password`. The latest version is always used. |
   | **Service Now Assignment Group Sys Id** | Optional 32-character sys_id. |

   When the instance URL is set, also fill in the username, vault and secret
   name; the form cannot detect a missing one, and ticket creation would then
   fail at run time.
5. The deployment grants the workflow identity `Key Vault Secrets User` at the
   configured vault scope. For stricter isolation, use a dedicated integration
   vault or have your platform team replace this with a secret-scoped grant.
6. Review/apply the Terraform change, or redeploy the form (Option A), and send
   a synthetic notification.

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

To disable new ticket creation, set `servicenow = null` and review/apply
(Option B), or clear the **Service Now Instance Url** field and redeploy
(Option A; the earlier Key Vault permission remains until you remove it).
Queued messages will then require only email; they are not saved for later ticket
creation once completed. Re-enabling does not backfill old messages.
