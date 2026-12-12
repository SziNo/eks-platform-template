terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0" # module: minimum version only, the root pins the exact range
    }
  }
}