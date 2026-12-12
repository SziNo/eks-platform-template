terraform {
  required_version = "~> 1.16"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0" # same major version as terraform/bootstrap
    }
  }

  # Partial configuration: no variables are allowed in a backend block, and the bucket name
  # is project-specific. The bucket and region come from backend.hcl at init time:
  #   terraform init -backend-config=backend.hcl
  backend "s3" {
    key          = "infra/terraform.tfstate" # the path of this root's state inside the bucket
    use_lockfile = true                      # native S3 locking (a .tflock object), no DynamoDB needed
    encrypt      = true
  }
}