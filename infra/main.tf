locals {
  # One name for the cluster, used everywhere (subnet tags in phase 1, the EKS cluster in phase 2),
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

module "eks" {
  source = "./modules/eks"

  cluster_name               = local.cluster_name
  kubernetes_version         = var.kubernetes_version
  private_subnet_ids         = module.network.private_subnet_ids # module output -> module input
  public_access_cidrs        = var.public_access_cidrs
  cluster_log_types          = var.cluster_log_types
  cluster_log_retention_days = var.cluster_log_retention_days
  system_node_group          = var.system_node_group # the whole object (ami_type, sizes, disk) in one argument
}

module "ecr" {
  source = "./modules/ecr"

  name         = var.project_name
  repositories = var.ecr_repositories
  force_delete = var.ecr_force_delete
}