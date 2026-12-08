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
    condition     = !strcontains(jsonencode(local.workflow_definition), "\"pattern\":") && !strcontains(jsonencode(local.workflow_definition), "\"patternProperties\":")
    error_message = "Logic Apps Parse JSON must not use unsupported regex schema keywords."
  }
  assert {
    condition     = local.condition_schema.properties.valid.type == "boolean" && local.condition_schema.properties.valid.enum == [true] && local.condition_schema.required == ["valid"]
    error_message = "Explicit validation must fail closed when its condition is not true."
  }
  assert {
    condition     = local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Validate_lock_location.inputs.content.valid == "@startsWith(body('Validate_lock')['location'], '${local.queue_url}/messages/')" && contains(local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Parse_notification.runAfter.Validate_lock_location, "Succeeded")
    error_message = "Validate the exact queue lock URL prefix before parsing or sending a notification."
  }
  assert {
    condition     = local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Validate_notification_id.inputs.content.valid == local.hex_conditions.notification_id && contains(local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Read_checkpoint.runAfter.Validate_notification_id, "Succeeded") && strcontains(local.hex_conditions.notification_id, ", 64)") && !strcontains(local.hex_conditions.notification_id, "toLower(")
    error_message = "Only lowercase 64-character hex notification IDs may reach checkpoint lookup."
  }
  assert {
    condition = alltrue([
      for digit in split("", "0123456789abcdef") :
      strcontains(local.hex_conditions.notification_id, ", '${digit}', '')")
    ])
    error_message = "Hex validation must strip every allowed digit and reject any remaining character."
  }
  assert {
    condition     = length(azurerm_storage_account.ledger) == 1 && length(azurerm_storage_table.checkpoints) == 1 && length(azurerm_role_assignment.ledger) == 1
    error_message = "The default must retain checkpoint storage and its least-privilege grant."
  }
  assert {
    condition     = contains(keys(local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions), "Read_checkpoint") && contains(keys(local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Send_email_if_needed.actions), "Save_email_checkpoint")
    error_message = "Default workflows must still read and save email checkpoints."
  }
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
  assert {
    condition     = !strcontains(jsonencode(local.workflow_definition), "\"pattern\":") && local.sn_actions.Validate_lookup_id.expression == "@greater(length(body('Validate_incident_lookup')['result']), 0)" && contains(local.sn_actions.Renew_before_create.runAfter.Validate_lookup_id, "Succeeded") && contains(local.sn_actions.Create_only_if_missing.actions.Validate_created_id.runAfter.Validate_created_incident, "Succeeded")
    error_message = "ServiceNow must use supported ID guards, handle empty lookup results, and gate later actions on validation."
  }
  assert {
    condition     = strcontains(local.hex_conditions.lookup_id, "toLower(") && strcontains(local.hex_conditions.created_id, "toLower(") && strcontains(local.hex_conditions.lookup_id, ", 32)") && strcontains(local.hex_conditions.created_id, ", 32)")
    error_message = "ServiceNow sys_id validation must retain 32-character case-insensitive hex semantics."
  }
}

run "storage_free_email" {
  command = apply
  variables {
    enable_checkpoints   = false
    storage_account_name = null
  }
  assert {
    condition     = length(azurerm_storage_account.ledger) == 0 && length(azurerm_storage_table.checkpoints) == 0 && length(azurerm_role_assignment.ledger) == 0 && local.ledger_url == null
    error_message = "Storage-free mode must create no account, table, or storage role, and expose no table URL."
  }
  assert {
    condition     = !strcontains(jsonencode(local.workflow_definition), "https://storage.azure.com/") && !strcontains(jsonencode(local.workflow_definition), ".table.core.windows.net") && !strcontains(jsonencode(local.workflow_definition), "Read_checkpoint") && !strcontains(jsonencode(local.workflow_definition), "Save_email_checkpoint")
    error_message = "Storage-free workflows must contain no storage calls or references to absent checkpoint actions."
  }
  assert {
    condition     = local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Restore_email_checkpoint.inputs.value == false && local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Restore_ticket_checkpoint.inputs.value == false
    error_message = "Both delivery flags must reset for EVERY message, not just once per workflow run."
  }
  assert {
    condition     = contains(local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Restore_email_checkpoint.runAfter.Validate_notification_id, "Succeeded") && contains(local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Restore_ticket_checkpoint.runAfter.Restore_email_checkpoint, "Succeeded")
    error_message = "Delivery resets must follow notification parsing and retain valid runAfter dependencies."
  }
  assert {
    condition     = contains(local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Renew_before_email.runAfter.Restore_ticket_checkpoint, "Succeeded") && contains(local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Send_email_if_needed.actions.Renew_after_email.runAfter.Email, "Succeeded")
    error_message = "Storage-free delivery must still renew its lock and wait for successful email."
  }
  assert {
    condition     = local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.Receive.inputs.method == "POST" && contains(local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Renew_lock.runAfter.Send_email_if_needed, "Succeeded") && contains(local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Renew_before_complete.runAfter.ServiceNow_if_enabled, "Succeeded") && local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Complete_message.inputs.method == "DELETE"
    error_message = "Disabling checkpoints must preserve peek-lock and completion after successful notification processing."
  }
}

run "storage_free_servicenow" {
  command = apply
  variables {
    enable_checkpoints   = false
    storage_account_name = null
    servicenow = {
      instance_url        = "https://example.service-now.com"
      username            = "integration"
      password_secret_uri = "https://examplevault.vault.azure.net/secrets/password"
      key_vault_id        = "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-test/providers/Microsoft.KeyVault/vaults/examplevault"
    }
  }
  assert {
    condition     = !contains(keys(local.sn_actions), "Save_ticket_checkpoint") && contains(keys(local.sn_actions), "Find_existing_incident") && contains(keys(local.sn_actions), "Create_only_if_missing")
    error_message = "Storage-free ServiceNow must omit checkpoint writes but preserve correlation lookup/create handling."
  }
  assert {
    condition     = !strcontains(jsonencode(local.workflow_definition), "https://storage.azure.com/") && !strcontains(jsonencode(local.workflow_definition), ".table.core.windows.net") && length(azurerm_storage_account.ledger) == 0 && length(azurerm_storage_table.checkpoints) == 0 && length(azurerm_role_assignment.ledger) == 0
    error_message = "Enabling ServiceNow must not reintroduce checkpoint storage or calls in storage-free mode."
  }
  assert {
    condition     = contains(local.sn_actions.Mark_ticket.runAfter.Renew_after_ticket, "Succeeded") && contains(local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.ServiceNow_if_enabled.runAfter.Renew_lock, "Succeeded") && contains(local.workflow_definition.actions.Drain_queue.actions.Iteration.actions.No_message.else.actions.Renew_before_complete.runAfter.ServiceNow_if_enabled, "Succeeded")
    error_message = "ServiceNow must complete successfully before message completion even without checkpoints."
  }
}
