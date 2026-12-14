provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = var.project_name
      Owner     = var.owner # whose resources these are (a shared AWS account)
      ManagedBy = "terraform"
      Component = "infra"
    }
  }
}