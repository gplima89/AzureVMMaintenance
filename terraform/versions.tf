terraform {
  required_version = ">= 1.6, < 2.0"
  # For production, enable this AFTER creating a separate state backend.
  # See docs/03-DeployWithTerraform.md: Protect Terraform state.
  # backend "azurerm" {}
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
  }
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
  tenant_id       = var.tenant_id
}
