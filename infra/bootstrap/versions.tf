terraform {
  # Root module: pin with ~> (allows 1.16+, but not 2.0)
  required_version = "~> 1.16"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0" # check the latest major version on the Terraform Registry
    }
  }

  # No backend block: the bootstrap keeps its own small state LOCALLY.
  # It creates the S3 bucket that every other root uses for its remote state.
}