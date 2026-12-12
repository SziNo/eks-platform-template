variable "name" {
  description = "Prefix of the role names (the project name): <name>-gha-<role>."
  type        = string
}

variable "github_repo" {
  description = "GitHub repository as owner/repo, e.g. SziNo/eks-platform-template. In a repo created from the template: THAT repo."
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repo))
    error_message = "github_repo must look like owner/repo."
  }
}

variable "github_environment" {
  description = "GitHub environment the apply job runs in (e.g. production). Required reviewers are set on it in phase 6."
  type        = string
}

variable "create_oidc_provider" {
  description = "true = create the GitHub OIDC provider. false = it already exists in the account (only ONE per account), look it up."
  type        = bool
}

variable "state_bucket_name" {
  description = "Terraform state bucket (from terraform/bootstrap). The read-only plan role still has to write the .tflock lock file."
  type        = string
}

variable "ecr_repository_arns" {
  description = "ECR repositories the ecr-push role may push to (least privilege: only these)."
  type        = list(string)
}