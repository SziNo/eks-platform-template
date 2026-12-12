module "lb_controller" {
  source = "./modules/lb-controller"

  cluster_name  = var.cluster_name
  region        = var.region
  vpc_id        = data.aws_eks_cluster.this.vpc_config[0].vpc_id # from the cluster itself (providers.tf)
  chart_version = var.lb_controller_chart_version
}

# The WHOLE module (10+ resources) exists or not: count on the module, not on every resource.
# References: module.karpenter[0].<output>
module "karpenter" {
  source = "./modules/karpenter"
  count  = var.enable_karpenter ? 1 : 0

  cluster_name              = var.cluster_name
  cluster_security_group_id = data.aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
  region                    = var.region
  chart_version             = var.karpenter_chart_version
  node_pool                 = var.karpenter_node_pool
}

# Next: gateway.tf, storage.tf