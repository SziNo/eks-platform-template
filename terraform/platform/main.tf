locals {
  # The same two tags as the provider's default_tags, for the AWS resources the CONTROLLERS create
  # (load balancers, Karpenter instances and their volumes). The provider tags never reach those.
  resource_tags = {
    Project = var.project_name
    Owner   = var.owner
  }
}

module "lb_controller" {
  source = "./modules/lb-controller"

  cluster_name  = var.cluster_name
  region        = var.region
  vpc_id        = data.aws_eks_cluster.this.vpc_config[0].vpc_id # from the cluster itself (providers.tf)
  chart_version = var.lb_controller_chart_version
  resource_tags = local.resource_tags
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
  resource_tags             = local.resource_tags

  # The LB Controller registers a webhook for every new Service before its own pods run; a chart that creates a
  # Service in that window is refused ("no endpoints available for service aws-load-balancer-webhook-service").
  # Karpenter's chart has a Service: it waits for the controller (the Dishpatch live session, 2026-12-30: the two
  # releases ran side by side and Karpenter's came 5 seconds early).
  depends_on = [module.lb_controller]
}

# Observability (phase 8): the whole module exists or not, like Karpenter. References: module.observability[0].<output>
module "observability" {
  source = "./modules/observability"
  count  = var.enable_observability ? 1 : 0

  settings = var.observability

  # More kube-prometheus-stack values from this root: none in the template. A project, or a template built on this
  # one, puts its own here (e.g. local.<name>_observability_values from its own .tf file in this root).
  extra_values = []

  # The stack runs on Karpenter nodes and stores its data on gp3 volumes: both must exist first,
  # and on destroy the stack goes first (its volumes are deleted while the EBS CSI driver still runs)
  depends_on = [module.lb_controller, module.karpenter, kubernetes_storage_class_v1.gp3] # lb_controller: its Service webhook (above)
}

module "gitops" {
  source = "./modules/gitops"
  count  = var.enable_gitops ? 1 : 0

  settings   = var.gitops
  monitoring = var.enable_observability

  # Argo CD runs on Karpenter nodes; with observability, its ServiceMonitor and alerts need the stack's CRDs first
  depends_on = [module.lb_controller, module.karpenter, module.observability] # lb_controller: its Service webhook
}

# Also in this root: gateway.tf (Envoy Gateway and the public Gateway), storage.tf (the default gp3 StorageClass)
