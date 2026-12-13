# ==========================================================================================
# node-role: the IAM role of a group of EC2 nodes (md 8.2).
# The kubelet and the container runtime use it (join the cluster, pull images), NOT the pods:
# pods get their own roles with Pod Identity (md 9), and IMDS hop limit 1 keeps them away from this one.
# Used by: the system managed node group (infra), the Karpenter nodes (platform), later more node groups.
# ==========================================================================================

locals {
  # The base policies EVERY node role gets. Fixed here on purpose: this list is the module's knowledge.
  # Map with readable keys (not the ARNs): short, stable addresses, e.g. ...attachment.base["ecr_pull"]
  # NOT here: AmazonEKS_CNI_Policy. The VPC CNI has its own Pod Identity role (md 9.6).
  base_policy_arns = {
    worker   = "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy"          # join the cluster, Pod Identity agent
    ecr_pull = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryPullOnly" # pull images only (narrower than ReadOnly)
    ssm      = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"       # SSM Session Manager: shell on the node without SSH
  }
}

# Trust policy: only EC2 instances can assume it (through an instance profile; the managed node group
# and Karpenter both create theirs)
data "aws_iam_policy_document" "assume_role" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "this" {
  name               = var.name
  assume_role_policy = data.aws_iam_policy_document.assume_role.json
}

resource "aws_iam_role_policy_attachment" "base" {
  for_each = local.base_policy_arns

  role       = aws_iam_role.this.name
  policy_arn = each.value
}

# Extra policies of a special node group. The set's values are the keys.
resource "aws_iam_role_policy_attachment" "extra" {
  for_each = var.extra_policy_arns

  role       = aws_iam_role.this.name
  policy_arn = each.value
}

# md 8.3: a managed node group gets this entry from EKS; self-managed nodes (Karpenter) need it from us.
# Type EC2_LINUX: username system:node:<name>, group system:nodes; no access policy and no RBAC needed
# (Node Authorizer + NodeRestriction). Without it the kubelet gets 401 and the node never becomes Ready.
resource "aws_eks_access_entry" "this" {
  count = var.access_entry == null ? 0 : 1

  cluster_name  = var.access_entry.cluster_name
  principal_arn = aws_iam_role.this.arn
  type          = "EC2_LINUX"
}