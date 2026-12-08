output "service_bus_namespace" {
  value       = azurerm_servicebus_namespace.main.name
  description = "Pass this namespace NAME to the collector installer."
}

output "queue_name" {
  value       = azurerm_servicebus_queue.events.name
  description = "Pass this queue name to the collector installer."
}

output "queue_resource_id" {
  value       = azurerm_servicebus_queue.events.id
  description = "Queue scope for sender role assignments managed separately at fleet scale."
}

output "logic_app_portal_url" {
  value       = "https://portal.azure.com/#resource${local.workflow_id}/overview"
  description = "Open after deployment to inspect workflow runs."
}

output "outlook_connection_portal_url" {
  value       = "https://portal.azure.com/#resource${azurerm_api_connection.outlook.id}/edit"
  description = "Authorize this connector before enabling the workflow."
}

output "workflow_identity_principal_id" {
  value = azurerm_user_assigned_identity.workflow.principal_id
}

output "checkpoint_table_url" {
  value       = local.ledger_url
  description = "Per-notification checkpoint table URL, or null when checkpoints are disabled; not an anonymous endpoint."
}
