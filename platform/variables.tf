# No defaults on purpose: every value comes from terraform.tfvars.

variable "project_name" {
  description = "Short project name (the same as in infra/)."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,18}[a-z0-9]$", var.project_name))
    error_message = "project_name must be 3-20 chars: lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "region" {
  description = "AWS region (the same as in infra/)."
  type        = string

  validation {
    condition     = can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]$", var.region))
    error_message = "region must look like an AWS region, e.g. eu-west-1."
  }
}

variable "cluster_name" {
  description = "Name of the EKS cluster created by infra/ (infra: terraform output -raw cluster_name)."
  type        = string
}

# ---------- AWS Load Balancer Controller ----------
variable "lb_controller_chart_version" {
  description = "aws-load-balancer-controller chart version (helm search repo eks/aws-load-balancer-controller). modules/lb-controller/iam_policy.json must match its APP version."
  type        = string
}

# ---------- Karpenter ----------
variable "enable_karpenter" {
  description = "true = Karpenter launches nodes for the apps. false = only the system managed node group (simpler, cheaper projects)."
  type        = bool
}