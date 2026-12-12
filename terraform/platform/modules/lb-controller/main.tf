# ==========================================================================================
# AWS Load Balancer Controller (md 11.1): needs rights in BOTH worlds.
#   Kubernetes: watches Services / Ingresses / Gateway objects  -> RBAC, comes with the Helm chart
#   AWS:        creates NLBs / ALBs, target groups, SG rules    -> IAM role (here), with Pod Identity
# ==========================================================================================

locals {
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller" # set in the chart values below; must match the association
}

# ---------- AWS side: customer managed policy from the OFFICIAL JSON (md 4.3) ----------
# Long, changes with every controller version: a standalone, versioned policy object.
# It limits deletes with tags (md 4.5): the controller may only delete load balancers it created
# (tag elbv2.k8s.aws/cluster). iam_policy.json is downloaded for the chart's app version.
resource "aws_iam_policy" "this" {
  name        = "${var.cluster_name}-aws-lbc"
  description = "AWS Load Balancer Controller (official policy, matches chart ${var.chart_version})"
  policy      = file("${path.module}/iam_policy.json") # path.module = the folder of THIS module
}

# The same generic Pod Identity trust as in terraform/infra/ (md 9.3): WHO gets the role is decided by the association
data "aws_iam_policy_document" "pod_identity_assume_role" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "this" {
  name               = "${var.cluster_name}-aws-lbc"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_assume_role.json
}

resource "aws_iam_role_policy_attachment" "this" {
  role       = aws_iam_role.this.name
  policy_arn = aws_iam_policy.this.arn # customer managed: its ARN has MY account ID, not "aws"
}

# Bridge 4 (md 9.3): this ServiceAccount in this namespace gets this role
resource "aws_eks_pod_identity_association" "this" {
  cluster_name    = var.cluster_name
  namespace       = local.namespace
  service_account = local.service_account
  role_arn        = aws_iam_role.this.arn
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

  # The association must exist BEFORE the pods start: credentials are set up when a pod is created (md 9.7).
  # Otherwise the first pods would start without AWS credentials and need a restart.
  depends_on = [
    aws_eks_pod_identity_association.this,
    aws_iam_role_policy_attachment.this,
  ]
}