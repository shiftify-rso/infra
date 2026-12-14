# A static public IP with a DNS label: the one public hostname <label>.<region>.cloudapp.azure.com (O-edge).
# Envoy's LoadBalancer Service uses it. It outlives the cluster's node resource group, so the hostname
# stays the same when the cluster is stopped and started.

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

variable "dns_label" {
  description = "Becomes <dns_label>.<location>.cloudapp.azure.com; must be unique in the region"
  type        = string
}

variable "tags" {
  type    = map(string)
  default = {}
}

resource "azurerm_public_ip" "this" {
  name                = var.name
  resource_group_name = var.resource_group_name
  location            = var.location
  allocation_method   = "Static"
  sku                 = "Standard"
  domain_name_label   = var.dns_label
  tags                = var.tags
}

output "id" {
  value = azurerm_public_ip.this.id
}

output "name" {
  value = azurerm_public_ip.this.name
}

output "ip_address" {
  value = azurerm_public_ip.this.ip_address
}

output "fqdn" {
  value = azurerm_public_ip.this.fqdn
}
