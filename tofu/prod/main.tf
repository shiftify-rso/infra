# The prod environment on AKS: resource group, public IP with DNS label, cluster.
# Run through scripts/aks.sh (make aks-up), which reads .env.azure and the state backend from it.
# Nothing account-specific is in this folder: the subscription comes from ARM_SUBSCRIPTION_ID.

terraform {
  required_version = ">= 1.10"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 5.16"
    }
  }
  # resource_group_name, storage_account_name, container_name and key come from -backend-config.
  backend "azurerm" {}
}

provider "azurerm" {
  features {}
  # make azure-setup registers the providers we need; don't register every provider Azure has.
  resource_provider_registrations = "none"
}

variable "region" {
  type = string
}

variable "node_size" {
  type = string
}

variable "node_count" {
  type = number
}

variable "name" {
  type    = string
  default = "shiftify"
}

variable "kubernetes_version" {
  type    = string
  default = "1.36"
}

variable "zone" {
  description = "Zone 2 is not available for our VM size on student subscriptions"
  type        = string
  default     = "1"
}

variable "os_disk_size_gb" {
  description = "Ephemeral OS disk: Standard_E2as_v4 has a 50 GiB local cache, where AKS places it. Images live here too"
  type        = number
  default     = 48
}

variable "dns_label" {
  type    = string
  default = "shiftify-rso"
}

locals {
  tags = { project = "shiftify", env = "prod" }
}

resource "azurerm_resource_group" "prod" {
  name     = "${var.name}-prod"
  location = var.region
  tags     = local.tags
}

module "public_ip" {
  source              = "../modules/public-ip"
  name                = "${var.name}-edge"
  resource_group_name = azurerm_resource_group.prod.name
  location            = var.region
  dns_label           = var.dns_label
  tags                = local.tags
}

module "aks" {
  source              = "../modules/aks"
  name                = var.name
  resource_group_name = azurerm_resource_group.prod.name
  location            = var.region
  kubernetes_version  = var.kubernetes_version
  node_size           = var.node_size
  node_count          = var.node_count
  zone                = var.zone
  os_disk_size_gb     = var.os_disk_size_gb
  public_ip_id        = module.public_ip.id
  tags                = local.tags
}

output "resource_group" {
  value = azurerm_resource_group.prod.name
}

output "cluster_name" {
  value = module.aks.name
}

output "kubernetes_version" {
  value = module.aks.kubernetes_version
}

output "public_ip_name" {
  value = module.public_ip.name
}

output "public_ip" {
  value = module.public_ip.ip_address
}

output "hostname" {
  value = module.public_ip.fqdn
}
