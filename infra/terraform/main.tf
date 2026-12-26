terraform {
  required_version = "= 1.14.3"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "= 4.57.0"
    }
  }
  backend "azurerm" {}
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}

variable "subscription_id" {
  type = string
}

variable "resource_group_name" {
  type = string
}

variable "github_repository" {
  type = string
  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "Use GitHub owner/repository."
  }
}

variable "github_environment" {
  type    = string
  default = "production"
}

variable "github_subject" {
  type        = string
  default     = null
  description = "Exact GitHub OIDC subject. Override the name-based default for repositories using immutable subjects."
  validation {
    condition     = var.github_subject == null || can(regex("^repo:[A-Za-z0-9_.@/-]+:environment:[A-Za-z0-9_.-]+$", var.github_subject))
    error_message = "Use the exact repo:owner/repository:environment:name subject, including immutable IDs when present."
  }
}

variable "identity_name" {
  type    = string
  default = "defender-rules-deployer"
}

data "azurerm_resource_group" "target" {
  name = var.resource_group_name
}

resource "azurerm_user_assigned_identity" "deployer" {
  name                = var.identity_name
  location            = data.azurerm_resource_group.target.location
  resource_group_name = data.azurerm_resource_group.target.name
}

resource "azurerm_federated_identity_credential" "github" {
  name                = "github-environment"
  resource_group_name = data.azurerm_resource_group.target.name
  parent_id           = azurerm_user_assigned_identity.deployer.id
  issuer              = "https://token.actions.githubusercontent.com"
  subject             = coalesce(var.github_subject, "repo:${var.github_repository}:environment:${var.github_environment}")
  audience            = ["api://AzureADTokenExchange"]
}

output "client_id" {
  value = azurerm_user_assigned_identity.deployer.client_id
}

output "principal_id" {
  value = azurerm_user_assigned_identity.deployer.principal_id
}

output "tenant_id" {
  value = azurerm_user_assigned_identity.deployer.tenant_id
}
