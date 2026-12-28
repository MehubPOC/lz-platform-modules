terraform {
  required_providers {
    azurerm = { source = "hashicorp/azurerm", version = "~> 5.0" }
  }
}

# ---- request inputs: one request file per spoke ----------------------------------------------
variable "request" {
  type        = string
  description = "Request number: a ticket ID in Part B, the portal number (REQ...) from Part E"
}
variable "name" {
  type        = string
  description = "Spoke name, <cloud>-<app>-<environment>, also the request file name"
}
variable "app_name" { type = string }
variable "environment" { type = string }
variable "region" { type = string }
variable "owner" { type = string }
variable "cost_centre" { type = string }
variable "cidr" {
  type = string
  validation {
    condition     = can(cidrhost(var.cidr, 0))
    error_message = "cidr must be a valid IPv4 CIDR."
  }
}
variable "budget" {
  description = "Monthly budget: from the request file (Part B) or the cost centre record (Part E)"
  type = object({
    amount     = number
    currency   = string
    thresholds = list(number)
    contacts   = list(string)
  })
  validation {
    condition     = var.budget.amount > 0 && length(var.budget.thresholds) >= 1 && length(var.budget.thresholds) <= 5 && alltrue([for t in var.budget.thresholds : t > 0 && t <= 1000]) && length(var.budget.contacts) >= 1
    error_message = "budget needs a positive amount, 1 to 5 thresholds between 1 and 1000, and at least one contact."
  }
}
variable "tags" {
  type        = map(string)
  description = "Tags: managed_by plus app, environment, cost_centre, owner and request"
}

variable "workload_repo" {
  type        = string
  default     = null
  description = "GitHub repository (owner/name) whose pipelines deploy apps into this spoke; null for none"
  validation {
    condition     = var.workload_repo == null || can(regex("^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$", var.workload_repo))
    error_message = "workload_repo must look like owner/name."
  }
}

# ---- platform inputs: from the platform JSON variable, never from request files ---------------
variable "hub_vnet" {
  type = object({ id = string, name = string, resource_group_name = string })
}
variable "subnet_newbits" {
  type        = number
  description = "How many bits to add to the spoke CIDR for the workload subnet"
}

resource "azurerm_resource_group" "spoke" {
  name     = "rg-${var.name}"
  location = var.region
  tags     = var.tags
}

resource "azurerm_virtual_network" "spoke" {
  name                = "vnet-${var.name}"
  resource_group_name = azurerm_resource_group.spoke.name
  location            = var.region
  address_space       = [var.cidr]
  tags                = var.tags
}

resource "azurerm_subnet" "workload" {
  name                 = "snet-workload"
  resource_group_name  = azurerm_resource_group.spoke.name
  virtual_network_name = azurerm_virtual_network.spoke.name
  address_prefixes     = [cidrsubnet(var.cidr, var.subnet_newbits, 0)]
}

# Security baseline: fixed in the module on purpose; requests can't change it.
resource "azurerm_network_security_group" "baseline" {
  name                = "nsg-${var.name}"
  resource_group_name = azurerm_resource_group.spoke.name
  location            = var.region
  tags                = var.tags

  security_rule {
    name                       = "deny-ssh-rdp-inbound"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Deny"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_ranges    = ["22", "3389"]
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

resource "azurerm_subnet_network_security_group_association" "workload" {
  subnet_id                 = azurerm_subnet.workload.id
  network_security_group_id = azurerm_network_security_group.baseline.id
}

resource "azurerm_virtual_network_peering" "spoke_to_hub" {
  name                      = "peer-to-hub"
  resource_group_name       = azurerm_resource_group.spoke.name
  virtual_network_name      = azurerm_virtual_network.spoke.name
  remote_virtual_network_id = var.hub_vnet.id
}

resource "azurerm_virtual_network_peering" "hub_to_spoke" {
  name                      = "peer-${var.name}"
  resource_group_name       = var.hub_vnet.resource_group_name
  virtual_network_name      = var.hub_vnet.name
  remote_virtual_network_id = azurerm_virtual_network.spoke.id
}

# Azure budgets are in the billing account's currency; the portal's currency is informational here.
resource "azurerm_consumption_budget_resource_group" "spoke" {
  name              = "budget-${var.name}"
  resource_group_id = azurerm_resource_group.spoke.id
  amount            = var.budget.amount
  time_grain        = "Monthly"
  time_period { start_date = formatdate("YYYY-MM-01'T'00:00:00Z", timestamp()) }
  dynamic "notification" {
    for_each = var.budget.thresholds
    content {
      operator       = "GreaterThan"
      threshold      = notification.value
      contact_emails = var.budget.contacts
    }
  }
  lifecycle { ignore_changes = [time_period] }
}

# ---- app platform: only when the request names a workload repository ---------------------------
# Three identities, each with one job and no secret: GitHub's OIDC token is the credential.
#   deploy  the repo's "<spoke>" environment: manages resources in this spoke only, cannot grant roles
#   plan    the repo's "<spoke>-plan" environment: reads only, for pull request plans
#   scan    the ZAP job inside the spoke: can only write scan reports
locals {
  apps    = var.workload_repo != null
  issuer  = "https://token.actions.githubusercontent.com"
  st_name = substr("st${replace(var.name, "-", "")}${substr(md5(var.name), 0, 6)}", 0, 24)
}

data "azurerm_client_config" "current" {}

resource "azurerm_subnet" "apps" {
  count                = local.apps ? 1 : 0
  name                 = "snet-apps"
  resource_group_name  = azurerm_resource_group.spoke.name
  virtual_network_name = azurerm_virtual_network.spoke.name
  address_prefixes     = [cidrsubnet(var.cidr, var.subnet_newbits, 1)]

  delegation {
    name = "container-apps"
    service_delegation {
      name    = "Microsoft.App/environments"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }

  lifecycle {
    precondition {
      condition     = tonumber(split("/", var.cidr)[1]) + var.subnet_newbits <= 27
      error_message = "Container Apps needs at least a /27: ask for a bigger spoke or fewer subnet bits."
    }
  }
}

resource "azurerm_subnet_network_security_group_association" "apps" {
  count                     = local.apps ? 1 : 0
  subnet_id                 = azurerm_subnet.apps[0].id
  network_security_group_id = azurerm_network_security_group.baseline.id
}

resource "azurerm_user_assigned_identity" "app" {
  for_each            = local.apps ? toset(["deploy", "plan", "scan"]) : toset([])
  name                = "id-${var.name}-${each.key}"
  resource_group_name = azurerm_resource_group.spoke.name
  location            = var.region
  tags                = var.tags
}

resource "azurerm_federated_identity_credential" "github" {
  for_each = local.apps ? {
    deploy = "repo:${var.workload_repo}:environment:${var.name}"
    plan   = "repo:${var.workload_repo}:environment:${var.name}-plan"
  } : {}
  name                      = "github-${each.key}"
  user_assigned_identity_id = azurerm_user_assigned_identity.app[each.key].id
  issuer                    = local.issuer
  audience                  = ["api://AzureADTokenExchange"]
  subject                   = each.value
}

# Terraform state and scan reports. Entra ID only (no keys); reachable from GitHub-hosted runners.
resource "azurerm_storage_account" "apps" {
  # Accepted for the PoC, each with its reason (Checkov reads these and reports them as skipped):
  #checkov:skip=CKV_AZURE_59:GitHub-hosted runners must reach state and reports; Entra-only auth, no keys, no public blobs
  #checkov:skip=CKV2_AZURE_33:Private endpoints need self-hosted runners in the hub; listed as a limit of the PoC
  #checkov:skip=CKV_AZURE_206:LRS is enough for PoC state and reports; blob versioning covers mistakes
  #checkov:skip=CKV2_AZURE_1:Microsoft-managed keys; customer-managed keys need a Key Vault per spoke
  #checkov:skip=CKV_AZURE_33:No queues are used in this account
  #checkov:skip=CKV_AZURE_43:The name is computed (st + spoke name + hash, cut to 24); Checkov cannot evaluate md5()
  count                           = local.apps ? 1 : 0
  name                            = local.st_name
  resource_group_name             = azurerm_resource_group.spoke.name
  location                        = var.region
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true
  allow_nested_items_to_be_public = false
  min_tls_version                 = "TLS1_2"
  local_user_enabled              = false
  tags                            = var.tags
  blob_properties {
    versioning_enabled = true # state history
    delete_retention_policy { days = 14 }
  }
}

resource "azurerm_storage_container" "apps" {
  #checkov:skip=CKV2_AZURE_21:Blob read logging adds Log Analytics cost; access is through three identities only
  for_each           = local.apps ? toset(["tfstate", "zap-reports"]) : toset([])
  name               = each.key
  storage_account_id = azurerm_storage_account.apps[0].id
}

resource "azurerm_storage_management_policy" "reports" {
  count              = local.apps ? 1 : 0
  storage_account_id = azurerm_storage_account.apps[0].id
  rule {
    name    = "expire-scan-reports"
    enabled = true
    filters {
      prefix_match = ["zap-reports/"]
      blob_types   = ["blockBlob"]
    }
    actions {
      base_blob {
        delete_after_days_since_modification_greater_than = 90
      }
    }
  }
}

locals {
  grants = local.apps ? {
    deploy-rg      = { who = "deploy", role = "Contributor", scope = azurerm_resource_group.spoke.id }
    deploy-state   = { who = "deploy", role = "Storage Blob Data Contributor", scope = azurerm_storage_container.apps["tfstate"].id }
    deploy-reports = { who = "deploy", role = "Storage Blob Data Reader", scope = azurerm_storage_container.apps["zap-reports"].id }
    plan-rg        = { who = "plan", role = "Reader", scope = azurerm_resource_group.spoke.id }
    plan-state     = { who = "plan", role = "Storage Blob Data Reader", scope = azurerm_storage_container.apps["tfstate"].id }
    scan-reports   = { who = "scan", role = "Storage Blob Data Contributor", scope = azurerm_storage_container.apps["zap-reports"].id }
  } : {}
}

resource "azurerm_role_assignment" "app" {
  for_each             = local.grants
  scope                = each.value.scope
  role_definition_name = each.value.role
  principal_id         = azurerm_user_assigned_identity.app[each.value.who].principal_id
  principal_type       = "ServicePrincipal"
}

output "spoke_id" { value = azurerm_virtual_network.spoke.id }

# Strings, because the portal stores outputs as text; Backstage turns them into GitHub environment variables.
output "workload_repo" { value = local.apps ? var.workload_repo : "" }
output "azure_tenant_id" { value = local.apps ? data.azurerm_client_config.current.tenant_id : "" }
output "azure_subscription_id" { value = local.apps ? data.azurerm_client_config.current.subscription_id : "" }
output "deploy_client_id" { value = local.apps ? azurerm_user_assigned_identity.app["deploy"].client_id : "" }
output "plan_client_id" { value = local.apps ? azurerm_user_assigned_identity.app["plan"].client_id : "" }
output "tf_state_account" { value = local.apps ? azurerm_storage_account.apps[0].name : "" }
output "tf_state_container" { value = local.apps ? "tfstate" : "" }
output "app_spoke_json" {
  description = "The app pipeline's 'spoke' Terraform variable, as JSON"
  value = local.apps ? jsonencode({
    resource_group_name  = azurerm_resource_group.spoke.name
    vnet_id              = azurerm_virtual_network.spoke.id
    app_subnet_id        = azurerm_subnet.apps[0].id
    scan_identity_id     = azurerm_user_assigned_identity.app["scan"].id
    scan_client_id       = azurerm_user_assigned_identity.app["scan"].client_id
    reports_account_name = azurerm_storage_account.apps[0].name
    reports_container    = "zap-reports"
  }) : ""
}
