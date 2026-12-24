# No defaults on purpose: every value comes from terraform.tfvars, so every decision is visible in one place.

variable "project_name" {
  description = "Short project name, used as a prefix in resource names (VPC, cluster, roles ...)."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,18}[a-z0-9]$", var.project_name))
    error_message = "project_name must be 3-20 chars: lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "owner" {
  description = "Who owns these resources: a short handle (not an e-mail). The Owner tag on every resource, next to Project; in a shared AWS account it tells whose they are."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,31}$", var.owner))
    error_message = "owner must be 2-32 chars: lowercase letters, digits and hyphens, starting with a letter (a short handle, not an e-mail)."
  }
}

variable "region" {
  description = "AWS region for the whole project."
  type        = string

  validation {
    condition     = can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]$", var.region))
    error_message = "region must look like an AWS region, e.g. eu-west-1."
  }
}

# ---------- Network ----------
variable "vpc_cidr" {
  description = "CIDR block of the VPC, e.g. 10.0.0.0/16."
  type        = string
}

variable "az_count" {
  description = "Number of Availability Zones (2 or 3). Production: 3."
  type        = number
}

variable "single_nat_gateway" {
  description = "true = one shared NAT gateway (cheaper, for dev); false = one per AZ (production)."
  type        = bool
}

# ---------- EKS ----------
variable "kubernetes_version" {
  description = "Kubernetes version, e.g. 1.37. Check: aws eks describe-cluster-versions (use STANDARD_SUPPORT)."
  type        = string
}

variable "public_access_cidrs" {
  description = "IPs that can reach the public Kubernetes API endpoint, e.g. [\"<my-ip>/32\"]. Never 0.0.0.0/0."
  type        = list(string)
}

variable "cluster_log_types" {
  description = "Control plane logs to CloudWatch: api, audit, authenticator, controllerManager, scheduler."
  type        = list(string)
}

variable "cluster_log_retention_days" {
  description = "Retention of the control plane logs in CloudWatch, in days."
  type        = number
}

variable "system_node_group" {
  description = "System managed node group: OS (ami_type), instance types, sizes (min <= desired <= max), disk size."
  type = object({
    ami_type       = string
    instance_types = list(string)
    min_size       = number
    desired_size   = number
    max_size       = number
    disk_size_gb   = number
  })
}

# ---------- Cluster access (md 7) ----------
variable "cluster_admin_principal_arns" {
  description = "IAM users/roles that get cluster admin (people). CI roles get no cluster access (phase 6). Never from aws_caller_identity (md 7.6)."
  type        = set(string)

  validation {
    condition = alltrue([
      for arn in var.cluster_admin_principal_arns :
      can(regex("^arn:aws:iam::[0-9]{12}:(user|role)/", arn)) && !strcontains(arn, "aws-reserved/")
    ])
    error_message = "Each item must be an IAM user or role ARN. For SSO roles, remove the 'aws-reserved/sso.amazonaws.com/...' path (md 7.6)."
  }
}

variable "namespace_editors" {
  description = "Optional: team name => IAM role that gets 'edit' rights only in the listed namespaces. {} = nobody."
  type = map(object({
    principal_arn = string
    namespaces    = list(string)
  }))
}

# ---------- ECR ----------
variable "ecr_repositories" {
  description = "ECR repositories, one per container image, e.g. [\"backend\", \"frontend\"]. [] = none (images elsewhere, e.g. GHCR): the ecr-push role then has no rights."
  type        = set(string)
}

variable "ecr_force_delete" {
  description = "true = destroy also deletes repositories with images (short-lived test env). false = safer (production)."
  type        = bool
}

# ---------- GitHub OIDC / CI (md 10) ----------
variable "github_oidc_subject_prefix" {
  description = "The start of the `sub` claim in this repository's GitHub OIDC tokens, without the situation part (:pull_request ...). The CI roles trust only this repository. Get it with: gh api repos/<owner>/<repo>/actions/oidc/customization/sub (the sub_claim_prefix field). In a repo created from the template: the NEW repo."
  type        = string
}

variable "github_environment" {
  description = "GitHub environment for the apply job, e.g. production (required reviewers are set on it in phase 6)."
  type        = string
}

variable "create_github_oidc_provider" {
  description = "true = create the GitHub OIDC provider; false = it already exists in the account (check: aws iam list-open-id-connect-providers)."
  type        = bool
}

variable "state_bucket_name" {
  description = "Name of the Terraform state bucket (output of terraform/bootstrap; the same as in backend.hcl)."
  type        = string
}