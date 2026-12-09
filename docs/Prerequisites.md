# Before you begin

[← Back to README](../README.md)

Check these requirements before using either deployment option.

## People and permissions

For a first deployment, ask your Azure administrator to help with the identity, deployment and installation steps.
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
- **Option A (button):** only a web browser signed in to the Azure portal.
- **Option B (Terraform):** on the deployment workstation, Terraform 1.6+ (1.7+
  for mocked tests), Azure CLI, PowerShell 7, and access to the Azure public APIs
  and Terraform registry.
- Deployment rights to create the resource group, Service Bus, Storage, managed
  identity, API connection, workflow and monitoring resources.
- Rights to create Azure role assignments: Contributor alone is **not enough**.
  Use the approved combination of resource-management and Role Based Access
  Control Administrator/User Access Administrator permissions. Do not grant the
  running VM or workflow Owner/Contributor. With ServiceNow, you also need this
  right on the Key Vault, which may be in another resource group.
- Subscription-level permission for the Service Health rule. Turn that option
  off (`enableServiceHealthAlert` in the form, `enable_service_health_alert` in
  Terraform) if that rule will be managed separately.
- A Microsoft 365 account with an Exchange Online mailbox and permission to
  authorize the Outlook connector. It sends mail as the authorized account.
  Use an approved integration account, not an employee's personal account.
- If ServiceNow is enabled: an approved integration account with read/create
  permission on the `incident` table and access to its `correlation_id` field.

Neither deployment option creates VMs, installs PowerShell, enables VM
identities, creates Microsoft 365 accounts, or bypasses organization policies.

## Network access

This selected low-cost design uses authenticated **public endpoints**:

| Component | Required access |
|---|---|
| VM | Local HTTP `169.254.169.254` for metadata/identity, bypassing proxies; HTTPS 443 to `<namespace>.servicebus.windows.net`. |
| Logic App | HTTPS to Service Bus, Microsoft 365 connector infrastructure, Table Storage when checkpoints are enabled; optionally Key Vault and ServiceNow. |
| Workstation | Azure portal (Option A), or Azure management/identity endpoints and Terraform/provider download endpoints (Option B). |

There is **no inbound listener on the VM**, and no VNet, subnet, peering or private
endpoint is created. A VNet would not make this Standard Service Bus endpoint
private. If your policy requires private connectivity, stop and redesign for
Service Bus Premium and a network-integrated workflow hosting plan.

Do not disable TLS validation. Have your network team approve required outbound
access and any TLS-inspecting proxy configuration for SYSTEM processes.
