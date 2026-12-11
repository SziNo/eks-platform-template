# No defaults on purpose: every value comes from terraform.tfvars, so every decision is visible in one place.

variable "project_name" {
  description = "Short project name, used as a prefix in resource names (VPC, cluster, roles ...)."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,18}[a-z0-9]$", var.project_name))
    error_message = "project_name must be 3-20 chars: lowercase letters, digits and hyphens, starting with a letter."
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