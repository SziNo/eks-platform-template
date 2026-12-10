variable "name" {
  description = "Name prefix for every network resource (e.g. the project name)."
  type        = string
}

variable "vpc_cidr" {
  description = "CIDR block of the VPC, e.g. 10.0.0.0/16."
  type        = string

  validation {
    condition     = can(cidrnetmask(var.vpc_cidr))
    error_message = "vpc_cidr must be a valid IPv4 CIDR block, e.g. 10.0.0.0/16."
  }
}

variable "az_count" {
  description = "Number of Availability Zones (one public and one private subnet in each). EKS needs at least 2."
  type        = number

  validation {
    condition     = var.az_count >= 2 && var.az_count <= 3
    error_message = "az_count must be 2 or 3."
  }
}

variable "single_nat_gateway" {
  description = "true = one shared NAT gateway (cheaper); false = one NAT gateway per AZ (high availability)."
  type        = bool
}

variable "cluster_name" {
  description = "EKS cluster name, used in the subnet tags that the LB Controller and Karpenter look for."
  type        = string
}