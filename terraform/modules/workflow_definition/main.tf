# Renders the Logic App workflow definition. It creates no Azure resources.
# The root Terraform deployment and the Deploy to Azure template generator both
# use this module, so the two deployment options run the same workflow.

terraform {
  required_version = ">= 1.6, < 2.0"
}

variable "queue_url" {
  type        = string
  description = "HTTPS URL of the Service Bus queue, without a trailing slash."
}

variable "ledger_url" {
  type        = string
  description = "Checkpoint table URL, or null when checkpoints are disabled."
  default     = null
}

variable "enable_checkpoints" {
  type = bool
}

variable "identity_id" {
  type        = string
  description = "Resource ID of the workflow's user-assigned managed identity."
}

variable "operations_email" {
  type = string
}

variable "poll_interval_minutes" {
  type = number
}

variable "servicenow" {
  type = object({
    instance_url            = string
    username                = string
    password_secret_uri     = string
    assignment_group_sys_id = string
  })
  default = null
}

locals {
  condition_schema = {
    type       = "object"
    required   = ["valid"]
    properties = { valid = { type = "boolean", enum = [true] } }
  }
  hex_checks = {
    notification_id = { value = "body('Parse_notification')['notificationId']", length = 64, ignore_case = false }
    lookup_id       = { value = "first(body('Validate_incident_lookup')['result'])['sys_id']", length = 32, ignore_case = true }
    created_id      = { value = "body('Validate_created_incident')['result']['sys_id']", length = 32, ignore_case = true }
  }
  # Parse JSON rejects regex patterns. Strip allowed digits to validate hex IDs.
  hex_conditions = {
    for name, check in local.hex_checks : name => format(
      "@and(equals(length(%s), %d), equals(%s%s%s, ''))",
      check.value, check.length,
      join("", [for digit in split("", "0123456789abcdef") : "replace("]),
      check.ignore_case ? "toLower(${check.value})" : check.value,
      join("", [for digit in split("", "0123456789abcdef") : ", '${digit}', '')"])
    )
  }
  servicenow_actions = jsondecode(var.servicenow == null ? "{}" : templatefile("${path.module}/servicenow-actions.json.tftpl", {
    instance_url              = var.servicenow.instance_url
    username_json             = jsonencode(var.servicenow.username)
    password_secret_uri       = var.servicenow.password_secret_uri
    assignment_group_json     = jsonencode(var.servicenow.assignment_group_sys_id)
    identity_id               = var.identity_id
    ledger_url                = var.ledger_url
    enable_checkpoints        = var.enable_checkpoints
    condition_schema_json     = jsonencode(local.condition_schema)
    lookup_id_condition_json  = jsonencode(local.hex_conditions.lookup_id)
    created_id_condition_json = jsonencode(local.hex_conditions.created_id)
  }))
  definition = jsondecode(templatefile("${path.module}/workflow.json.tftpl", {
    queue_url                      = var.queue_url
    ledger_url                     = var.ledger_url
    enable_checkpoints             = var.enable_checkpoints
    condition_schema_json          = jsonencode(local.condition_schema)
    notification_id_condition_json = jsonencode(local.hex_conditions.notification_id)
    identity_id                    = var.identity_id
    operations_email_json          = jsonencode(var.operations_email)
    interval                       = var.poll_interval_minutes
    servicenow_enabled             = var.servicenow != null
    servicenow_actions             = jsonencode(local.servicenow_actions)
  }))
}

output "definition" {
  value = local.definition
}

output "servicenow_actions" {
  value = local.servicenow_actions
}

output "condition_schema" {
  value = local.condition_schema
}

output "hex_conditions" {
  value = local.hex_conditions
}
