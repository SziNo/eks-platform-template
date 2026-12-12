variable "cluster_name" {
  description = "Name of the EKS cluster (prefix of the IAM names, discovery tag value)."
  type        = string
}

variable "cluster_security_group_id" {
  description = "The security group EKS created for the cluster. Karpenter nodes get it (found by the discovery tag)."
  type        = string
}

variable "region" {
  description = "AWS region: used in the ARNs and conditions of the controller policy."
  type        = string
}