locals {
  # One name for the cluster, used everywhere (subnet tags in phase 1, the EKS cluster in phase 2),
  # so the Karpenter / LB Controller tags always match the real cluster name.
  cluster_name = "${var.project_name}-eks"

  # The same two tags as the provider's default_tags, for what is NOT created by Terraform itself:
  # the EBS volumes the EBS CSI driver creates for PVCs, and the system node group's EC2 instances and
  # their volumes (launched by the node group from the launch template). The provider tags never reach those.
  resource_tags = {
    Project = var.project_name
    Owner   = var.owner
  }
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
  resource_tags              = local.resource_tags
}

module "ecr" {
  source = "./modules/ecr"

  name         = var.project_name
  repositories = var.ecr_repositories
  force_delete = var.ecr_force_delete
}

module "github_oidc" {
  source = "./modules/github-oidc"

  name                  = var.project_name
  github_subject_prefix = var.github_oidc_subject_prefix
  github_environment    = var.github_environment
  create_oidc_provider  = var.create_github_oidc_provider
  state_bucket_name     = var.state_bucket_name
  ecr_repository_arns   = module.ecr.repository_arns # the ecr-push role may push only to these
}