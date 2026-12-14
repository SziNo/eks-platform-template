variable "cluster_name" {
  description = "Name of the EKS cluster (prefix of the IAM names, and a chart value)."
  type        = string
}

variable "region" {
  description = "AWS region. Passed to the chart, because the controller cannot read it from IMDS (hop limit 1)."
  type        = string
}

variable "vpc_id" {
  description = "VPC of the cluster. Passed to the chart, because the controller cannot read it from IMDS (hop limit 1)."
  type        = string
}

variable "chart_version" {
  description = "Version of the aws-load-balancer-controller Helm chart. iam_policy.json must match its app version."
  type        = string
}

variable "resource_tags" {
  description = "Tags on every AWS resource the controller creates (load balancers, target groups, security groups), e.g. { Project, Owner }."
  type        = map(string)
}
