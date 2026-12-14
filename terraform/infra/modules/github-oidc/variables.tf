variable "name" {
  description = "Prefix of the role names (the project name): <name>-gha-<role>."
  type        = string
}

variable "github_subject_prefix" {
  description = "Start of the `sub` claim of this repository's OIDC tokens: repo:owner/repo, or with the immutable subject repo:owner@id/repo@id. The situation (:pull_request ...) is added here."
  type        = string

  validation {
    condition     = can(regex("^repo:[A-Za-z0-9_.-]+(@[0-9]+)?/[A-Za-z0-9_.-]+(@[0-9]+)?$", var.github_subject_prefix))
    error_message = "github_subject_prefix must look like repo:owner/repo or repo:owner@123/repo@456 (no :pull_request at the end)."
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