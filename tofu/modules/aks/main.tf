# An AKS cluster on the free tier: one node pool in one zone, Azure CNI Overlay with Cilium, no paid add-ons.
# See SPEC.md → AKS cluster for the reasons behind each setting.

terraform {
  required_providers {
    azurerm = { source = "hashicorp/azurerm" }
  }
}

variable "name" {
  type = string
}

variable "resource_group_name" {
  type = string
}

variable "location" {
  type = string
}

variable "kubernetes_version" {
  description = "Minor version, e.g. 1.36; AKS picks its latest patch"
  type        = string
}

variable "node_size" {
  type = string
}

variable "node_count" {
  type = number
}

variable "zone" {
  description = "All nodes in one zone, so a disk can reattach to the other node"
  type        = string
}

variable "os_disk_size_gb" {
  description = "Ephemeral OS disk size; must fit the VM size's local cache disk"
  type        = number
}

variable "public_ip_id" {
  description = "Public IP that the cluster's load balancer may attach (gets Network Contributor on it)"
  type        = string
}

variable "tags" {
  type    = map(string)
  default = {}
}

resource "azurerm_kubernetes_cluster" "this" {
  name                = var.name
  resource_group_name = var.resource_group_name
  location            = var.location
  dns_prefix          = var.name
  node_resource_group = "${var.resource_group_name}-nodes"
  kubernetes_version  = var.kubernetes_version
  sku_tier            = "Free"
  tags                = var.tags

  # Upgrades only by hand (README → AKS → Upgrades): the quota leaves no room for a surge node.
  # "Unmanaged" lets Ubuntu install security updates in place, without reimaging nodes.
  automatic_upgrade_channel = null
  node_os_upgrade_channel   = "Unmanaged"

  default_node_pool {
    name                        = "system"
    vm_size                     = var.node_size
    node_count                  = var.node_count
    zones                       = [var.zone]
    orchestrator_version        = var.kubernetes_version
    os_disk_type                = "Ephemeral"
    os_disk_size_gb             = var.os_disk_size_gb
    temporary_name_for_rotation = "systemtmp"
    tags                        = var.tags
  }

  # Our own fixed node pool; no node auto-provisioning (Karpenter).
  node_provisioning_profile {
    mode = "Manual"
  }

  identity {
    type = "SystemAssigned"
  }

  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    network_data_plane  = "cilium"
    network_policy      = "cilium"
    load_balancer_sku   = "standard"
    outbound_type       = "loadBalancer"
  }

  lifecycle {
    # AKS's default (max surge 10%, i.e. one extra node). Upgrades go through az (README → AKS → Upgrades).
    ignore_changes = [default_node_pool[0].upgrade_settings]
  }
}

# Lets the cloud controller attach our static public IP to Envoy's LoadBalancer Service.
resource "azurerm_role_assignment" "public_ip" {
  scope                = var.public_ip_id
  role_definition_name = "Network Contributor"
  principal_id         = azurerm_kubernetes_cluster.this.identity[0].principal_id
}

output "name" {
  value = azurerm_kubernetes_cluster.this.name
}

output "node_resource_group" {
  value = azurerm_kubernetes_cluster.this.node_resource_group
}

output "kubernetes_version" {
  value = azurerm_kubernetes_cluster.this.current_kubernetes_version
}
