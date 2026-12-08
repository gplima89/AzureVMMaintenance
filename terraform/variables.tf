variable "subscription_id" {
  type        = string
  description = "Subscription in which the central resources will be created."
  validation {
    condition     = can(regex("^[0-9a-fA-F-]{36}$", var.subscription_id))
    error_message = "Supply a subscription GUID."
  }
}

variable "tenant_id" {
  type        = string
  description = "Entra tenant shared by the central resources and monitored VMs."
  validation {
    condition     = can(regex("^[0-9a-fA-F-]{36}$", var.tenant_id))
    error_message = "Supply a tenant GUID."
  }
}

variable "location" {
  type        = string
  description = "Azure public-cloud region, for example eastus2."
  default     = "eastus2"
}

variable "name_prefix" {
  type        = string
  description = "Short lowercase prefix for resource names."
  default     = "vmdisruption"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,19}$", var.name_prefix))
    error_message = "Use 3-20 lowercase letters, digits or hyphens, beginning with a letter."
  }
}

variable "resource_group_name" {
  type        = string
  description = "Name of the NEW resource group managed by this deployment."
}

variable "service_bus_namespace" {
  type        = string
  description = "Globally unique Service Bus namespace (6-50 letters/digits/hyphens)."
  validation {
    condition     = can(regex("^[a-zA-Z][a-zA-Z0-9-]{4,48}[a-zA-Z0-9]$", var.service_bus_namespace))
    error_message = "Use a valid, globally unique Service Bus namespace."
  }
}

variable "storage_account_name" {
  type        = string
  description = "Globally unique checkpoint storage name. Required when enable_checkpoints is true; may be null when false."
  default     = null
  validation {
    condition     = var.storage_account_name == null ? true : can(regex("^[a-z0-9]{3,24}$", var.storage_account_name))
    error_message = "Use 3-24 lowercase letters and digits."
  }
}

variable "enable_checkpoints" {
  type        = bool
  description = "Persist successful email/ticket channels in Table Storage. False creates no checkpoint storage or grant; retries may resend notifications."
  default     = true
}

variable "queue_name" {
  type        = string
  description = "Queue to which VM collectors send."
  default     = "vm-disruptions"
  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{0,49}$", var.queue_name))
    error_message = "Use 1-50 lowercase letters, digits or hyphens, beginning with a letter or digit."
  }
}

variable "operations_email" {
  type        = string
  description = "Single mailbox that receives VM notifications and infrastructure alerts."
  validation {
    condition     = can(regex("^[^\\s@;]+@[^\\s@;]+\\.[^\\s@;]+$", var.operations_email))
    error_message = "Supply one email address, not a distribution list of addresses. An actual distribution-group address is allowed."
  }
}

variable "vm_sender_principal_ids" {
  type        = set(string)
  description = "Explicit system-assigned VM identity OBJECT/principal GUIDs to grant queue-scoped send access. Not resource IDs or application IDs."
  default     = []
  validation {
    condition     = alltrue([for id in var.vm_sender_principal_ids : can(regex("^[0-9a-fA-F-]{36}$", id))])
    error_message = "Each sender principal ID must be a GUID."
  }
}

variable "sender_group_principal_id" {
  type        = string
  description = "Optional existing Entra security-group object ID. Platform admins manage VM identity membership. Prefer this over one role assignment per VM at fleet scale."
  default     = null
  validation {
    condition     = var.sender_group_principal_id == null ? true : can(regex("^[0-9a-fA-F-]{36}$", var.sender_group_principal_id))
    error_message = "Supply a security-group object GUID or null."
  }
}

variable "enable_workflow" {
  type        = bool
  description = "Keep false until the Outlook connection is authorized and monitoring is ready."
  default     = false
}

variable "poll_interval_minutes" {
  type        = number
  description = "Central queue polling interval; one minute is recommended. Not the VM IMDS polling interval."
  default     = 1
  validation {
    condition     = var.poll_interval_minutes >= 1 && var.poll_interval_minutes <= 15 && floor(var.poll_interval_minutes) == var.poll_interval_minutes
    error_message = "Use an integer between 1 and 15."
  }
}

variable "backlog_alert_threshold" {
  type        = number
  description = "Alert when active messages exceed this count for the evaluation window."
  default     = 100
  validation {
    condition     = var.backlog_alert_threshold >= 1 && floor(var.backlog_alert_threshold) == var.backlog_alert_threshold
    error_message = "Use a positive whole-message threshold."
  }
}

variable "enable_service_health_alert" {
  type        = bool
  description = "Create a Service Health email alert in the CENTRAL subscription only. Repeat separately for other subscriptions."
  default     = true
}

variable "servicenow" {
  type = object({
    instance_url            = string
    username                = string
    password_secret_uri     = string
    key_vault_id            = string
    assignment_group_sys_id = optional(string, "")
  })
  description = "Optional ServiceNow Table API integration. Password must already exist in Key Vault; never place it in Terraform. Null disables ticket creation."
  default     = null
  validation {
    condition = var.servicenow == null ? true : (
      can(regex("^https://[a-zA-Z0-9-]+\\.service-now\\.com$", var.servicenow.instance_url)) &&
      can(regex("^https://[a-zA-Z0-9-]+\\.vault\\.azure\\.net/secrets/[a-zA-Z0-9-]+(/[a-zA-Z0-9]+)?$", var.servicenow.password_secret_uri)) &&
      can(regex("^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft.KeyVault/vaults/[^/]+$", var.servicenow.key_vault_id)) &&
      var.servicenow.username != "" &&
      (var.servicenow.assignment_group_sys_id == "" || can(regex("^[a-fA-F0-9]{32}$", var.servicenow.assignment_group_sys_id)))
    )
    error_message = "Use an HTTPS *.service-now.com instance (no trailing slash), username, valid Azure public-cloud Key Vault secret URI and vault resource ID, and optional 32-character assignment group sys_id."
  }
}

variable "tags" {
  type        = map(string)
  description = "Tags applied to supported central resources."
  default     = { purpose = "vm-disruption-notifications" }
}
