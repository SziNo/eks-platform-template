# ==========================================================================================
# pod-identity-role: an IAM role for a Kubernetes ServiceAccount via EKS Pod Identity (md 9.3).
# The shared part of every Pod Identity role: generic trust + role + policies + association.
# Callers decide only WHAT the role may do (permissions) and WHO gets it (association).
# Used by: platform add-ons (LB controller, Karpenter), EKS add-ons (infra), later the apps.
# ==========================================================================================

# One GENERIC trust policy for every Pod Identity role (md 9.3, 13.3).
# Nothing cluster-specific in it: WHO gets the role is NOT decided here (unlike IRSA's `sub`
# condition, md 9.2), but by the association: cluster + namespace + ServiceAccount -> role.
data "aws_iam_policy_document" "assume_role" {
  statement {
    # sts:TagSession: Pod Identity attaches session tags (cluster, namespace, ServiceAccount name),
    # usable for ABAC in policies (md 9.5)
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"] # the EKS Pod Identity service
    }
  }
}

resource "aws_iam_role" "this" {
  name               = var.name
  assume_role_policy = data.aws_iam_policy_document.assume_role.json
}

# ---------- Permissions (md 4.3) ----------

# Customer managed policies: created here, one per map key.
# The key becomes part of the name, e.g. szino-project-eks-karpenter-controller-interruption
resource "aws_iam_policy" "this" {
  for_each = var.permissions.policies

  name        = "${var.name}-${each.key}"
  description = "Pod Identity role ${var.name}: ${each.key}"
  policy      = each.value
}

resource "aws_iam_role_policy_attachment" "custom" {
  for_each = aws_iam_policy.this # same keys as the policies

  role       = aws_iam_role.this.name
  policy_arn = each.value.arn
}

# Existing policies (e.g. AWS managed): only attached. The set's values are the keys.
resource "aws_iam_role_policy_attachment" "managed" {
  for_each = var.permissions.managed_policy_arns

  role       = aws_iam_role.this.name
  policy_arn = each.value
}

# ---------- Bridge 4 (md 9.3): this ServiceAccount in this namespace gets this role ----------
# 0 or 1: null means the caller links the role another way (an EKS add-on's own
# pod_identity_association block).
resource "aws_eks_pod_identity_association" "this" {
  count = var.association == null ? 0 : 1

  cluster_name    = var.association.cluster_name
  namespace       = var.association.namespace
  service_account = var.association.service_account
  role_arn        = aws_iam_role.this.arn
}

# A new association takes a few seconds to reach EKS's pod admission. A pod created before that gets no
# AWS_CONTAINER_CREDENTIALS_* variables, falls back to the node's metadata service and has NO AWS access, until it is
# restarted (the AIOps template's live test: its Deployment was created one second after the association).
# Callers wait for the whole module (depends_on = [module.<role>]), so they wait for this too. terraform_data and a
# local sleep, not the time provider: no new provider in every root's lock file.
resource "terraform_data" "association_ready" {
  count = var.association == null ? 0 : 1

  triggers_replace = aws_eks_pod_identity_association.this[0].id

  provisioner "local-exec" {
    command = "sleep 20"
  }
}