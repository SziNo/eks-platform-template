provider "aws" {
  region = var.region

  # Added to every resource this provider creates (Budgets and Cost Explorer are global, but they are tagged too)
  default_tags {
    tags = {
      Project   = var.project_name
      Owner     = var.owner # whose resources these are (a shared AWS account)
      ManagedBy = "terraform"
      Component = "cost-guardian"
    }
  }
}
