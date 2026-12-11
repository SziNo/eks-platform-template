variable "cluster_name" {
  description = "Name of the EKS cluster. Also the prefix of the IAM role names."
  type        = string
}

variable "kubernetes_version" {
  description = "Kubernetes version of the control plane, e.g. 1.37 (use a version in standard support)."
  type        = string

  validation {
    condition     = can(regex("^1\\.[0-9]+$", var.kubernetes_version))
    error_message = "kubernetes_version must look like 1.37."
  }
}

variable "private_subnet_ids" {
  description = "Private subnet IDs: the control plane network interfaces and the nodes go here."
  type        = list(string)
}

variable "public_access_cidrs" {
  description = "CIDR blocks that can reach the public Kubernetes API endpoint (e.g. my own IP as /32)."
  type        = list(string)

  validation {
    condition     = alltrue([for c in var.public_access_cidrs : can(cidrnetmask(c)) && c != "0.0.0.0/0"])
    error_message = "public_access_cidrs must be valid CIDR blocks, and 0.0.0.0/0 (the whole internet) is not allowed."
  }
}

variable "cluster_log_types" {
  description = "Control plane log types sent to CloudWatch, e.g. [\"api\", \"audit\", \"authenticator\"]."
  type        = list(string)
}

variable "cluster_log_retention_days" {
  description = "How many days CloudWatch keeps the control plane logs."
  type        = number
}