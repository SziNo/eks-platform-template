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

variable "system_node_group" {
  description = "System managed node group (CoreDNS, LB Controller, Karpenter controller run here)."
  type = object({
    # OS of the nodes. The CPU architecture must match instance_types:
    # x86_64 -> e.g. t3.medium, ARM_64 -> Graviton, e.g. t4g.medium
    ami_type       = string
    instance_types = list(string)
    min_size       = number
    desired_size   = number
    max_size       = number
    disk_size_gb   = number # the volume for container images (Bottlerocket: data volume, AL2023: root volume)
  })

  validation {
    condition = contains(
      ["BOTTLEROCKET_x86_64", "BOTTLEROCKET_ARM_64", "AL2023_x86_64_STANDARD", "AL2023_ARM_64_STANDARD"],
      var.system_node_group.ami_type
    )
    error_message = "ami_type must be BOTTLEROCKET_x86_64, BOTTLEROCKET_ARM_64, AL2023_x86_64_STANDARD or AL2023_ARM_64_STANDARD."
  }

  # Fields of ONE object variable can be checked against each other (works in every Terraform version)
  validation {
    condition = (
      var.system_node_group.min_size >= 1 &&
      var.system_node_group.min_size <= var.system_node_group.desired_size &&
      var.system_node_group.desired_size <= var.system_node_group.max_size
    )
    error_message = "system_node_group sizes must be: 1 <= min_size <= desired_size <= max_size."
  }
}

variable "resource_tags" {
  description = "Tags for the AWS resources that Terraform does not create itself, e.g. { Project, Owner }: the EBS volumes of PVCs, the system nodes and their volumes."
  type        = map(string)
}
