terraform {
  required_version = "~> 1.16"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0" # same major version as terraform/infra/
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.0" # check the latest major on the Terraform Registry (this code uses the 3.x syntax)
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.0" # check the latest major on the Terraform Registry
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0" # the generated Grafana admin password (modules/observability)
    }
  }

  # Partial configuration, like terraform/infra/: the bucket comes from backend.hcl.
  # Its own key: one bucket, a separate state file for each root.
  backend "s3" {
    key          = "platform/terraform.tfstate"
    use_lockfile = true
    encrypt      = true
  }
}