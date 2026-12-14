# ==========================================================================================
# AWS Load Balancer Controller (md 11.1): needs rights in BOTH worlds.
#   Kubernetes: watches Services / Ingresses / Gateway objects  -> RBAC, comes with the Helm chart
#   AWS:        creates NLBs / ALBs, target groups, SG rules    -> IAM role (here), with Pod Identity
# ==========================================================================================

locals {
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller" # set in the chart values below; must match the association
}

# ---------- AWS side: Pod Identity role with the OFFICIAL policy (md 4.3, 9.3) ----------
# Trust, role, policy, attachment and association come from the shared module.
# The policy is the official JSON, downloaded for the chart's app version (chart: var.chart_version).
# It limits deletes with tags (md 4.5): the controller may only delete load balancers it created
# (tag elbv2.k8s.aws/cluster).
module "role" {
  source = "../../../modules/pod-identity-role" # terraform/modules/, shared by several roots

  name = "${var.cluster_name}-aws-lbc"

  permissions = {
    # customer managed: long and changes with every controller version (md 4.3)
    policies = {
      official = file("${path.module}/iam_policy.json") # path.module = the folder of THIS module
    }
  }

  # Bridge 4 (md 9.3): this ServiceAccount in this namespace gets this role
  association = {
    cluster_name    = var.cluster_name
    namespace       = local.namespace
    service_account = local.service_account
  }
}

# ---------- Kubernetes side: the controller itself (Helm) ----------
resource "helm_release" "this" {
  name       = "aws-load-balancer-controller"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = var.chart_version
  namespace  = local.namespace

  # Values as HCL -> YAML (yamlencode), instead of many `set` entries
  values = [yamlencode({
    clusterName = var.cluster_name

    # IMDS is out of reach for pods (hop limit 1, md 8.4), so region and VPC are given explicitly.
    # Without them the controller tries IMDS, times out and does not start.
    region = var.region
    vpcId  = var.vpc_id

    # Project and Owner on every load balancer, target group and security group the controller creates:
    # the provider's default_tags never reach them, and teardown.sh / the cost reports look for these tags.
    defaultTags = var.resource_tags

    serviceAccount = {
      create = true # the chart creates the ServiceAccount (and its RBAC)
      name   = local.service_account
      # No eks.amazonaws.com/role-arn annotation: that would be IRSA (md 9.2). Pod Identity uses the association.
    }

    replicaCount = 2 # webhooks: one replica down must not block every Service / Ingress change

    # Run on the system node group (label from phase 2), not on Karpenter nodes
    nodeSelector = {
      "node-role" = "system"
    }
  })]

  # The association and the policy attachment must exist BEFORE the pods start: credentials are
  # set up when a pod is created (md 9.7). Otherwise the first pods start without AWS credentials.
  # depends_on on a whole module: waits for every resource in it.
  depends_on = [module.role]
}
