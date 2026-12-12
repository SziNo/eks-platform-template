module "lb_controller" {
  source = "./modules/lb-controller"

  cluster_name  = var.cluster_name
  region        = var.region
  vpc_id        = data.aws_eks_cluster.this.vpc_config[0].vpc_id # from the cluster itself (providers.tf)
  chart_version = var.lb_controller_chart_version
}

# Next: karpenter (count = enable_karpenter), gateway.tf, storage.tf