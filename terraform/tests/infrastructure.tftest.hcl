mock_provider "azurerm" {
  mock_data "azurerm_managed_api" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000001/providers/Microsoft.Web/locations/eastus2/managedApis/office365"
    }
  }
}

override_resource {
  target = azurerm_resource_group.main
  values = {
    id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-test"
  }
}

override_resource {
  target = azurerm_servicebus_namespace.main
  values = {
    id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-test/providers/Microsoft.ServiceBus/namespaces/testnamespace"
  }
}

override_resource {
  target = azurerm_servicebus_queue.events
  values = {
    id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-test/providers/Microsoft.ServiceBus/namespaces/testnamespace/queues/vm-disruptions"
  }
}

override_resource {
  target = azurerm_storage_account.ledger
  values = {
    id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-test/providers/Microsoft.Storage/storageAccounts/testledger"
  }
}

override_resource {
  target = azurerm_user_assigned_identity.workflow
  values = {
    id           = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/test-workflow"
    principal_id = "00000000-0000-0000-0000-000000000003"
  }
}

override_resource {
  target = azurerm_api_connection.outlook
  values = {
    id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-test/providers/Microsoft.Web/connections/test-outlook"
  }
}

override_resource {
  target = azurerm_monitor_action_group.operations
  values = {
    id = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-test/providers/Microsoft.Insights/actionGroups/test-operations"
  }
}

variables {
  subscription_id       = "00000000-0000-0000-0000-000000000001"
  tenant_id             = "00000000-0000-0000-0000-000000000002"
  resource_group_name   = "rg-test"
  service_bus_namespace = "testnamespace"
  storage_account_name  = "testledger"
  operations_email      = "ops@example.com"
}

run "safe_defaults" {
  command = apply
  assert {
    condition     = azurerm_servicebus_namespace.main.sku == "Standard" && !azurerm_servicebus_namespace.main.local_auth_enabled
    error_message = "Messaging must use Standard with key-based authentication disabled."
  }
  assert {
    condition     = azurerm_servicebus_queue.events.requires_duplicate_detection && azurerm_servicebus_queue.events.dead_lettering_on_message_expiration
    error_message = "Deduplication and expired-message dead lettering must be enabled."
  }
  assert {
    condition     = jsondecode(azurerm_resource_group_template_deployment.workflow.template_content).resources[0].properties.state == "Disabled"
    error_message = "Initial deployments must not process messages before Outlook is authorized."
  }
  assert {
    condition     = local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.Receive.inputs.method == "POST"
    error_message = "Receive must use non-destructive peek-lock, not receive-and-delete."
  }
  assert {
    condition     = local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Complete_message.inputs.method == "DELETE"
    error_message = "Messages must be explicitly completed only after delivery."
  }
  assert {
    condition     = length(local.sn_actions) == 0
    error_message = "ServiceNow must be absent unless explicitly configured."
  }
  assert {
    condition     = local.workflow_definition.triggers.Poll_queue.runtimeConfiguration.concurrency.runs == 1
    error_message = "Checkpoint processing requires a single concurrent workflow run per queue."
  }
  assert {
    condition     = contains(local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Complete_message.runAfter.Renew_before_complete, "Succeeded")
    error_message = "Completion must follow the final successful lock renewal, after notifications."
  }
  assert {
    condition     = contains(local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.ServiceNow_if_enabled.runAfter.Renew_lock, "Succeeded")
    error_message = "The optional ticket path must run only after email/checkpoint handling and a renewed lock."
  }
  assert {
    condition     = local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Parse_notification.inputs.schema.properties.schemaVersion.enum == [1, 2]
    error_message = "The workflow must accept legacy pending notifications and new content-revision notifications."
  }
  assert {
    condition = alltrue([
      for field in ["description", "eventSource", "durationInSeconds"] :
      contains(local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Parse_notification.inputs.schema.oneOf[1].required, field) &&
      contains(keys(local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Parse_notification.inputs.schema.properties), field)
    ])
    error_message = "Schema 2 notifications must carry validated description, source and duration fields."
  }
  assert {
    condition     = local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Parse_notification.inputs.schema.properties.eventStatus.enum == ["Scheduled", "Started"]
    error_message = "The production workflow must not silently enable preview Advisory processing."
  }
}

run "servicenow_and_senders" {
  command = apply
  variables {
    enable_workflow           = true
    vm_sender_principal_ids   = ["00000000-0000-0000-0000-000000000004"]
    sender_group_principal_id = "00000000-0000-0000-0000-000000000005"
    servicenow = {
      instance_url        = "https://example.service-now.com"
      username            = "integration"
      password_secret_uri = "https://examplevault.vault.azure.net/secrets/password"
      key_vault_id        = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-test/providers/Microsoft.KeyVault/vaults/examplevault"
    }
  }
  assert {
    condition     = local.sn_actions.Get_ServiceNow_password.inputs.authentication.type == "ManagedServiceIdentity"
    error_message = "The ServiceNow password must be retrieved at runtime with managed identity."
  }
  assert {
    condition     = contains(local.sn_actions.Get_ServiceNow_password.runtimeConfiguration.secureData.properties, "outputs")
    error_message = "The Key Vault response must be hidden in workflow run history."
  }
  assert {
    condition     = length(azurerm_role_assignment.senders) == 1 && length(azurerm_role_assignment.sender_group) == 1
    error_message = "Explicit sender and security-group enrollment must both be supported."
  }
  assert {
    condition     = azurerm_role_assignment.receiver.scope == azurerm_servicebus_queue.events.id
    error_message = "The workflow receiver must not receive namespace-wide access."
  }
  assert {
    condition     = contains(local.sn_actions.Mark_ticket.runAfter.Renew_after_ticket, "Succeeded") && contains(local.sn_actions.Save_ticket_checkpoint.runAfter.Mark_ticket, "Succeeded")
    error_message = "A successful ticket path must renew its lock and persist its checkpoint."
  }
}
