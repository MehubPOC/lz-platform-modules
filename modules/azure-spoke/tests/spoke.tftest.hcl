# terraform test -var-file=tests/request.example.tfvars.json   (or any request file written by the portal)
mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = { tenant_id = "11111111-1111-1111-1111-111111111111", subscription_id = "00000000-0000-0000-0000-000000000000" }
  }
  mock_resource "azurerm_user_assigned_identity" {
    defaults = {
      id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-x/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-x"
      principal_id = "33333333-3333-3333-3333-333333333333"
      client_id    = "44444444-4444-4444-4444-444444444444"
    }
  }
  mock_resource "azurerm_resource_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-x" }
  }
  mock_resource "azurerm_storage_account" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-x/providers/Microsoft.Storage/storageAccounts/stx" }
  }
  mock_resource "azurerm_virtual_network" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-x/providers/Microsoft.Network/virtualNetworks/vnet-x" }
  }
  mock_resource "azurerm_subnet" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-x/providers/Microsoft.Network/virtualNetworks/vnet-x/subnets/s" }
  }
  mock_resource "azurerm_network_security_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-x/providers/Microsoft.Network/networkSecurityGroups/nsg-x" }
  }
  mock_resource "azurerm_storage_container" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-x/providers/Microsoft.Storage/storageAccounts/stx/blobServices/default/containers/c" }
  }
}

variables {
  hub_vnet       = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hub/providers/Microsoft.Network/virtualNetworks/vnet-hub", name = "vnet-hub", resource_group_name = "rg-hub" }
  subnet_newbits = 1
}

run "spoke_uses_request_values" {
  command = plan
  assert {
    condition     = azurerm_virtual_network.spoke.address_space == toset([var.cidr]) && azurerm_resource_group.spoke.location == var.region
    error_message = "network must use the request's CIDR and region"
  }
  assert {
    condition     = azurerm_consumption_budget_resource_group.spoke.amount == var.budget.amount && length(azurerm_consumption_budget_resource_group.spoke.notification) == length(var.budget.thresholds)
    error_message = "budget must come from the cost centre"
  }
  assert {
    condition     = azurerm_resource_group.spoke.tags["cost_centre"] == var.cost_centre
    error_message = "tags must carry the cost centre"
  }
}

run "rejects_bad_budget" {
  command = plan
  variables { budget = { amount = 0, currency = "USD", thresholds = [], contacts = [] } }
  expect_failures = [var.budget]
}

run "no_app_platform_unless_asked" {
  command = plan
  assert {
    condition     = length(azurerm_user_assigned_identity.app) == 0 && length(azurerm_subnet.apps) == 0 && output.app_spoke_json == ""
    error_message = "a spoke without a workload repo gets no app identities, subnet or storage"
  }
}

run "app_platform_for_a_workload_repo" {
  command = apply
  variables { workload_repo = "example-org/inventory" }
  assert {
    condition     = azurerm_federated_identity_credential.github["deploy"].subject == "repo:example-org/inventory:environment:${var.name}" && azurerm_federated_identity_credential.github["plan"].subject == "repo:example-org/inventory:environment:${var.name}-plan"
    error_message = "the deploy and plan identities trust only that repo's spoke environments"
  }
  assert {
    condition     = !contains(keys(azurerm_federated_identity_credential.github), "scan")
    error_message = "the scan identity must not be usable from GitHub"
  }
  assert {
    condition     = !azurerm_storage_account.apps[0].shared_access_key_enabled && azurerm_storage_account.apps[0].min_tls_version == "TLS1_2" && !azurerm_storage_account.apps[0].allow_nested_items_to_be_public
    error_message = "state and report storage is Entra-only, private and TLS 1.2"
  }
  assert {
    condition     = alltrue([for g in azurerm_role_assignment.app : !contains(["Owner", "User Access Administrator", "Role Based Access Control Administrator"], g.role_definition_name)])
    error_message = "no app identity may grant roles"
  }
  assert {
    condition     = azurerm_subnet.apps[0].delegation[0].service_delegation[0].name == "Microsoft.App/environments" && azurerm_subnet.apps[0].address_prefixes[0] == cidrsubnet(var.cidr, var.subnet_newbits, 1)
    error_message = "the app subnet is the spoke's second subnet, delegated to Container Apps"
  }
  assert {
    condition     = jsondecode(output.app_spoke_json).reports_container == "zap-reports" && output.tf_state_container == "tfstate"
    error_message = "outputs give the app pipeline what it needs"
  }
}

run "rejects_bad_repo" {
  command = plan
  variables { workload_repo = "not a repo" }
  expect_failures = [var.workload_repo]
}

run "app_platform_needs_room_for_container_apps" {
  command = plan
  variables {
    workload_repo = "example-org/inventory"
    cidr          = "10.20.4.0/27"
  }
  expect_failures = [azurerm_subnet.apps]
}
