# Provider requirements of the module.
# Modules use ">=" (minimum); the roots pin the exact version with "~>" and the lock file.

terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0"
    }
  }
}