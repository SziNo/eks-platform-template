provider "aws" {
  region = var.region

  # Added to every resource this provider creates: you can see in the console what belongs to which project
  default_tags {
    tags = {
      Project   = var.project_name
      ManagedBy = "terraform"
      Component = "bootstrap"
    }
  }
}