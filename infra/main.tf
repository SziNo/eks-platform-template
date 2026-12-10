locals {
  # One name for the cluster, used everywhere (subnet tags now, the EKS cluster in phase 2),
  # so the Karpenter / LB Controller tags always match the real cluster name.
  cluster_name = "${var.project_name}-eks"
}

module "network" {
  source = "./modules/network"

  name               = var.project_name
  vpc_cidr           = var.vpc_cidr
  az_count           = var.az_count
  single_nat_gateway = var.single_nat_gateway
  cluster_name       = local.cluster_name
}