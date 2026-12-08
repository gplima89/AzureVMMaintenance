locals {
  queue_url   = "https://${var.service_bus_namespace}.servicebus.windows.net/${var.queue_name}"
  ledger_url  = var.enable_checkpoints ? "https://${var.storage_account_name}.table.core.windows.net/notificationcheckpoints" : null
  workflow_id = "${azurerm_resource_group.main.id}/providers/Microsoft.Logic/workflows/${var.name_prefix}-notify"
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
  sn_actions = jsondecode(var.servicenow == null ? "{}" : templatefile("${path.module}/servicenow-actions.json.tftpl", {
    instance_url              = var.servicenow.instance_url
    username_json             = jsonencode(var.servicenow.username)
    password_secret_uri       = var.servicenow.password_secret_uri
    assignment_group_json     = jsonencode(var.servicenow.assignment_group_sys_id)
    identity_id               = azurerm_user_assigned_identity.workflow.id
    ledger_url                = local.ledger_url
    enable_checkpoints        = var.enable_checkpoints
    condition_schema_json     = jsonencode(local.condition_schema)
    lookup_id_condition_json  = jsonencode(local.hex_conditions.lookup_id)
    created_id_condition_json = jsonencode(local.hex_conditions.created_id)
  }))
  workflow_definition = jsondecode(templatefile("${path.module}/workflow.json.tftpl", {
    queue_url                      = local.queue_url
    ledger_url                     = local.ledger_url
    enable_checkpoints             = var.enable_checkpoints
    condition_schema_json          = jsonencode(local.condition_schema)
    notification_id_condition_json = jsonencode(local.hex_conditions.notification_id)
    identity_id                    = azurerm_user_assigned_identity.workflow.id
    operations_email_json          = jsonencode(var.operations_email)
    interval                       = var.poll_interval_minutes
    servicenow_enabled             = var.servicenow != null
    servicenow_actions             = jsonencode(local.sn_actions)
  }))
}

resource "azurerm_resource_group" "main" {
  name     = var.resource_group_name
  location = var.location
  tags     = var.tags
}

resource "azurerm_servicebus_namespace" "main" {
  name                          = var.service_bus_namespace
  location                      = azurerm_resource_group.main.location
  resource_group_name           = azurerm_resource_group.main.name
  sku                           = "Standard"
  minimum_tls_version           = "1.2"
  local_auth_enabled            = false
  public_network_access_enabled = true
  tags                          = var.tags
}

resource "azurerm_servicebus_queue" "events" {
  name                                    = var.queue_name
  namespace_id                            = azurerm_servicebus_namespace.main.id
  lock_duration                           = "PT5M"
  max_size_in_megabytes                   = 5120
  requires_duplicate_detection            = true
  duplicate_detection_history_time_window = "P7D"
  default_message_ttl                     = "P7D"
  dead_lettering_on_message_expiration    = true
  max_delivery_count                      = 10
  partitioning_enabled                    = false
}

resource "azurerm_user_assigned_identity" "workflow" {
  name                = "${var.name_prefix}-workflow"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  tags                = var.tags
}

resource "azurerm_role_assignment" "senders" {
  for_each                         = var.vm_sender_principal_ids
  scope                            = azurerm_servicebus_queue.events.id
  role_definition_name             = "Azure Service Bus Data Sender"
  principal_id                     = each.value
  skip_service_principal_aad_check = true
}

resource "azurerm_role_assignment" "sender_group" {
  count                = var.sender_group_principal_id == null ? 0 : 1
  scope                = azurerm_servicebus_queue.events.id
  role_definition_name = "Azure Service Bus Data Sender"
  principal_id         = var.sender_group_principal_id
  principal_type       = "Group"
}

resource "azurerm_role_assignment" "receiver" {
  scope                            = azurerm_servicebus_queue.events.id
  role_definition_name             = "Azure Service Bus Data Receiver"
  principal_id                     = azurerm_user_assigned_identity.workflow.principal_id
  skip_service_principal_aad_check = true
}

moved {
  from = azurerm_storage_account.ledger
  to   = azurerm_storage_account.ledger[0]
}

moved {
  from = azurerm_storage_table.checkpoints
  to   = azurerm_storage_table.checkpoints[0]
}

moved {
  from = azurerm_role_assignment.ledger
  to   = azurerm_role_assignment.ledger[0]
}

resource "azurerm_storage_account" "ledger" {
  count                           = var.enable_checkpoints ? 1 : 0
  name                            = var.storage_account_name
  resource_group_name             = azurerm_resource_group.main.name
  location                        = azurerm_resource_group.main.location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true
  allow_nested_items_to_be_public = false
  public_network_access_enabled   = true
  tags                            = var.tags

  lifecycle {
    precondition {
      condition     = var.storage_account_name != null
      error_message = "Set storage_account_name when enable_checkpoints is true."
    }
  }
}

resource "azurerm_storage_table" "checkpoints" {
  count              = var.enable_checkpoints ? 1 : 0
  name               = "notificationcheckpoints"
  storage_account_id = azurerm_storage_account.ledger[0].id
}

resource "azurerm_role_assignment" "ledger" {
  count                            = var.enable_checkpoints ? 1 : 0
  scope                            = "${azurerm_storage_account.ledger[0].id}/tableServices/default/tables/${azurerm_storage_table.checkpoints[0].name}"
  role_definition_name             = "Storage Table Data Contributor"
  principal_id                     = azurerm_user_assigned_identity.workflow.principal_id
  skip_service_principal_aad_check = true
}

resource "azurerm_role_assignment" "servicenow_secret" {
  count                            = var.servicenow == null ? 0 : 1
  scope                            = var.servicenow.key_vault_id
  role_definition_name             = "Key Vault Secrets User"
  principal_id                     = azurerm_user_assigned_identity.workflow.principal_id
  skip_service_principal_aad_check = true
}

data "azurerm_managed_api" "outlook" {
  name     = "office365"
  location = azurerm_resource_group.main.location
}

resource "azurerm_api_connection" "outlook" {
  name                = "${var.name_prefix}-outlook"
  resource_group_name = azurerm_resource_group.main.name
  managed_api_id      = data.azurerm_managed_api.outlook.id
  display_name        = "VM disruption operations email"
  tags                = var.tags
  lifecycle {
    # OAuth consent is an explicit post-deployment operator step.
    ignore_changes = [parameter_values]
  }
}

resource "azurerm_resource_group_template_deployment" "workflow" {
  name                = "${var.name_prefix}-workflow"
  resource_group_name = azurerm_resource_group.main.name
  deployment_mode     = "Incremental"
  template_content = jsonencode({
    "$schema"      = "https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#"
    contentVersion = "1.0.0.0"
    resources = [{
      type       = "Microsoft.Logic/workflows"
      apiVersion = "2019-05-01"
      name       = "${var.name_prefix}-notify"
      location   = azurerm_resource_group.main.location
      tags       = var.tags
      identity = {
        type                   = "UserAssigned"
        userAssignedIdentities = { (azurerm_user_assigned_identity.workflow.id) = {} }
      }
      properties = {
        state      = var.enable_workflow ? "Enabled" : "Disabled"
        definition = local.workflow_definition
        parameters = {
          "$connections" = {
            value = {
              office365 = {
                id             = data.azurerm_managed_api.outlook.id
                connectionId   = azurerm_api_connection.outlook.id
                connectionName = azurerm_api_connection.outlook.name
              }
            }
          }
        }
      }
    }]
    outputs = {}
  })
  depends_on = [
    azurerm_role_assignment.receiver,
    azurerm_role_assignment.ledger,
    azurerm_role_assignment.servicenow_secret
  ]
}

resource "azurerm_monitor_action_group" "operations" {
  name                = "${var.name_prefix}-operations"
  resource_group_name = azurerm_resource_group.main.name
  short_name          = "VmOps"
  email_receiver {
    name                    = "operations"
    email_address           = var.operations_email
    use_common_alert_schema = true
  }
  tags = var.tags
}

resource "azurerm_monitor_metric_alert" "deadletters" {
  name                = "${var.name_prefix}-deadletters"
  resource_group_name = azurerm_resource_group.main.name
  scopes              = [azurerm_servicebus_namespace.main.id]
  description         = "Messages require investigation in the dead-letter queue. They are NOT automatically replayed."
  severity            = 2
  frequency           = "PT1M"
  window_size         = "PT5M"
  criteria {
    metric_namespace = "Microsoft.ServiceBus/namespaces"
    metric_name      = "DeadletteredMessages"
    aggregation      = "Average"
    operator         = "GreaterThan"
    threshold        = 0
    dimension {
      name     = "EntityName"
      operator = "Include"
      values   = [azurerm_servicebus_queue.events.name]
    }
  }
  action { action_group_id = azurerm_monitor_action_group.operations.id }
  tags = var.tags
}

resource "azurerm_monitor_metric_alert" "backlog" {
  name                = "${var.name_prefix}-backlog"
  resource_group_name = azurerm_resource_group.main.name
  scopes              = [azurerm_servicebus_namespace.main.id]
  description         = "Notification backlog is growing. Depth does not prove message age or timely delivery."
  severity            = 2
  frequency           = "PT1M"
  window_size         = "PT5M"
  criteria {
    metric_namespace = "Microsoft.ServiceBus/namespaces"
    metric_name      = "ActiveMessages"
    aggregation      = "Average"
    operator         = "GreaterThan"
    threshold        = var.backlog_alert_threshold
    dimension {
      name     = "EntityName"
      operator = "Include"
      values   = [azurerm_servicebus_queue.events.name]
    }
  }
  action { action_group_id = azurerm_monitor_action_group.operations.id }
  tags = var.tags
}

resource "azurerm_monitor_metric_alert" "workflow_failures" {
  name                = "${var.name_prefix}-workflow-failures"
  resource_group_name = azurerm_resource_group.main.name
  scopes              = [local.workflow_id]
  severity            = 2
  frequency           = "PT1M"
  window_size         = "PT5M"
  criteria {
    metric_namespace = "Microsoft.Logic/workflows"
    metric_name      = "RunsFailed"
    aggregation      = "Total"
    operator         = "GreaterThan"
    threshold        = 0
  }
  action { action_group_id = azurerm_monitor_action_group.operations.id }
  depends_on = [azurerm_resource_group_template_deployment.workflow]
  tags       = var.tags
}

resource "azurerm_monitor_activity_log_alert" "service_health" {
  count               = var.enable_service_health_alert ? 1 : 0
  name                = "${var.name_prefix}-service-health"
  resource_group_name = azurerm_resource_group.main.name
  location            = "global"
  scopes              = ["/subscriptions/${var.subscription_id}"]
  description         = "Service Health notifications in the central subscription, directly to operations email."
  criteria {
    category = "ServiceHealth"
  }
  action { action_group_id = azurerm_monitor_action_group.operations.id }
  tags = var.tags
}
