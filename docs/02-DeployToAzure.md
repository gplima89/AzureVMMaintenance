# Option A: Deploy to Azure button (no Terraform)

[← Back to README](../README.md)

Prefer infrastructure as code? Use [Option B: Terraform](03-DeployWithTerraform.md) instead. Do not manage the same resources with both options.

The button opens this project's ARM template
([deploy/azuredeploy.json](../deploy/azuredeploy.json)) in the Azure portal as a
form. Its defaults match the configuration that was tested end to end: email
only, no checkpoint Storage account, and the Logic App switched **off** until
you authorize email.

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fgplima89%2FAzureVMMaintenance%2Fmain%2Fdeploy%2Fazuredeploy.json)

## Step 1. Open the form

Select **Deploy to Azure** and sign in with an account that has the permissions
listed in [prerequisites](01-Prerequisites.md). A **Custom deployment** page opens.
The button always uses the template on this repository's `main` branch.

## Step 2. Fill in the form

Under **Project details**:

- **Subscription:** the subscription that will hold the central resources.
- **Resource group:** select **Create new** and enter a dedicated name, for
  example `rg-vm-disruption-prod`. A dedicated group makes later removal simple.
- **Region:** where the resource group is created. The resources use the same
  region unless you change **Location** below.

Under **Instance details** (the portal shows each field's help when you hover
over the **i** icon):

| Form field | What to enter |
|---|---|
| **Location** | Leave the default to use the resource group's region. |
| **Name Prefix** | Short name such as `vmnotice`: 3-20 lowercase letters, digits or hyphens, starting with a letter. It is used to name every resource. |
| **Operations Email** | **Required.** One mailbox or distribution-group address that receives disruption emails and infrastructure alerts. |
| **Enable Checkpoints** | Leave **false** to start. **true** adds a small Table Storage account that reduces duplicate emails/tickets after retries. That account uses a public endpoint with Microsoft Entra sign-in only; if your organization's Azure Policy disables Storage public access, the Logic App cannot reach it, so keep **false**. |
| **Vm Sender Principal Ids** | Leave `[]` and grant VMs in step 5, or enter VM identity Object (principal) IDs as a JSON list: `["<first VM object ID>", "<second VM object ID>"]`. |
| **Sender Group Principal Id** | Optional. Object ID of an existing Entra security group of VM identities. Preferred for many VMs. |
| **Enable Workflow** | Leave **false**. You switch it on in step 7, after email is authorized. |
| **Enable Service Health Alert** | **true** emails Azure Service Health notices for this subscription. Choose **false** if you lack subscription-level permission or already have such alerts. |
| **Service Now ...** (5 fields) | Leave **all blank** for email only. To create ServiceNow incidents, see [ServiceNow guide](05-ServiceNow.md). |
| **Service Bus Namespace Name** | Leave blank to generate a unique name. |
| **Queue Name** | Leave `vm-disruptions`. |
| **Checkpoint Storage Account Name** | Leave blank to generate a unique name (used only when checkpoints are enabled). |
| **Poll Interval Minutes** | Leave `1`. Larger values cost slightly less but delay warnings. |
| **Backlog Alert Threshold** | Leave `100`. |
| **Tags** | Optional JSON labels, for example `{"purpose":"vm-disruption-notifications","owner":"ops-team"}`. |

No field asks for a password. Never type one into the form.

## Step 3. Review and create

1. Select **Review + create**. Azure checks the values and your permissions.
   Fix any red messages; see [troubleshooting](09-Troubleshooting.md).
2. **This step creates billable resources.** Service Bus Standard has a monthly
   base charge (about US$10 at retail list price when this was tested). Logic App
   runs, alerts and optional storage add small usage charges. Use the
   [Azure pricing calculator](https://azure.microsoft.com/pricing/calculator/) for
   your region and agreement.
3. Select **Create**. Deployment normally takes 3-5 minutes.

## Step 4. Save the outputs

When **Your deployment is complete** appears, select **Outputs** in the left
menu. You can always return later through the resource group's
**Settings > Deployments** page.

| Output | Use it for |
|---|---|
| `collectorInstallCommand` | Ready-made installer command for each VM ([collector installation](04-InstallCollector.md#install-the-collector-on-a-pilot-windows-vm)). |
| `serviceBusNamespace`, `queueName` | The values the VM collector needs. |
| `outlookConnectionPortalUrl` | Step 6: authorize email. |
| `logicAppPortalUrl` | Step 7: enable the workflow and view its runs. |
| `queueResourceId` | Where to grant VM send permissions. |
| `workflowIdentityPrincipalId` | The workflow's identity, for audits. |

## Step 5. Let VMs send to the queue

Skip this if you entered VM or group IDs in the form. Otherwise, for each pilot
VM (with its system-assigned identity enabled, [managed identity setup](04-InstallCollector.md#set-up-a-pilot-vms-managed-identity)):

1. Open the Service Bus namespace from the resource group, then
   **Entities > Queues > vm-disruptions**.
2. Select **Access control (IAM) > Add > Add role assignment**.
3. Choose the role **Azure Service Bus Data Sender**, then **Next**.
4. For **Assign access to**, choose **Managed identity**, select **+ Select
   members**, choose **Virtual machine**, select the VMs, then **Select**.
5. Select **Review + assign**.

Assign the role on the **queue**, not the namespace or subscription. New
permissions can take from minutes to several hours to take effect.

## Step 6. Authorize email

1. Open `outlookConnectionPortalUrl`.
2. Select **Authorize** and complete the Microsoft sign-in window. Allow pop-ups
   if the browser blocks it, and **wait until the window closes**.
3. Only then select **Save**.
4. On the connection's **Overview**, confirm **Status** is **Connected**. If it
   still shows an error, sign-in did not finish; repeat steps 2-3.

Use an approved integration mailbox; email is sent as the authorized account.

## Step 7. Turn on the Logic App

Open `logicAppPortalUrl` and select **Enable**. It checks the queue every
minute. **Run history** should show successful runs even when the queue is empty.
You can also test the alert email from the action group
(`<prefix>-operations`) with its **Test** button.

Continue with [collector installation](04-InstallCollector.md#install-the-collector-on-a-pilot-windows-vm) to
install the collector and send a safe test notification.

## Changing settings later

1. Open the resource group, then **Settings > Deployments**, select the latest
   deployment and choose **Redeploy**. The form opens with the previous values.
2. Keep the same resource group and **Name Prefix**. A different prefix creates
   a second, separate set of resources.
3. Set **Enable Workflow** to **true** if the Logic App is already on. Leaving it
   **false** switches the Logic App off again.
4. Do not change **Service Bus Namespace Name** or **Queue Name** after VMs are
   installed; they would keep sending to the old queue.

In testing, redeploying kept an authorized Outlook connection **Connected**.
Still check its status after every redeploy.

Turning an option off does **not** delete what it created earlier. For example,
an old checkpoint Storage account or ServiceNow Key Vault permission remains.
Delete those manually if no longer needed.

## What the button creates

| Resource | Name |
|---|---|
| Workflow managed identity | `<prefix>-workflow` |
| Service Bus Standard namespace and queue | `<prefix>-<unique>` / `vm-disruptions` |
| Outlook (Office 365) API connection | `<prefix>-outlook` |
| Logic App (Consumption) | `<prefix>-notify` |
| Action group and alerts | `<prefix>-operations`, `-deadletters`, `-backlog`, `-workflow-failures`, optional `-service-health` |
| Optional checkpoint Storage account and table | `vmdcp<unique>` / `notificationcheckpoints` |
| Queue-scoped permissions | Receiver for the workflow; Sender for the VMs/group you entered |
| Optional Key Vault permission (ServiceNow) | Created by a nested deployment named `<prefix>-keyvault-access` |

## Remove the deployment

To remove central resources, first stop senders, drain/review queues and preserve
required audit/checkpoint data.

Delete the dedicated resource group in the portal
(**Delete resource group**, then type its name). This removes the queue,
workflow, connection, alerts, optional checkpoint storage and their
permissions. If you used ServiceNow, also remove the workflow identity's
**Key Vault Secrets User** assignment from the vault's **Access control (IAM)**
page, because that vault is outside the deleted group.

Deletion removes the queue, checkpoint store, workflow and dedicated resource
group; it is not a recovery action for an error.
