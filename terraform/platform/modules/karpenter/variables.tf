variable "cluster_name" {
  description = "Name of the EKS cluster (prefix of the IAM names, discovery tag value)."
  type        = string
}

variable "cluster_security_group_id" {
  description = "The security group EKS created for the cluster. Karpenter nodes get it (found by the discovery tag)."
  type        = string
}

variable "region" {
  description = "AWS region: used in the ARNs and conditions of the controller policy, and passed to the controller."
  type        = string
}

variable "chart_version" {
  description = "Karpenter Helm chart version (= the Karpenter release without the v, e.g. 1.15.4)."
  type        = string
}

variable "node_pool" {
  description = "What nodes Karpenter may launch (EC2NodeClass + NodePool of the local chart)."
  type = object({
    ami_alias               = string       # e.g. "bottlerocket@latest" (production: pin a version)
    data_volume_size_gb     = number       # Bottlerocket data volume (/dev/xvdb): container images
    capacity_types          = list(string) # "spot", "on-demand"
    instance_categories     = list(string) # e.g. ["c", "m", "t"]
    cpu_limit               = number       # max vCPUs of ALL nodes of the pool together
    memory_limit_gi         = number       # max memory (GiB) of ALL nodes of the pool together
    excluded_instance_sizes = list(string) # the root's default already applied: ["nano", "micro", "small"]
  })

  validation {
    condition     = startswith(var.node_pool.ami_alias, "bottlerocket@")
    error_message = "ami_alias must be a Bottlerocket alias (e.g. bottlerocket@latest): the block device mappings assume Bottlerocket's two volumes."
  }

  validation {
    condition     = length(var.node_pool.capacity_types) > 0 && alltrue([for t in var.node_pool.capacity_types : contains(["spot", "on-demand"], t)])
    error_message = "capacity_types must contain \"spot\" and/or \"on-demand\"."
  }
}

variable "resource_tags" {
  description = "Tags on every EC2 instance (and its volumes) Karpenter launches, e.g. { Project, Owner }."
  type        = map(string)
}
