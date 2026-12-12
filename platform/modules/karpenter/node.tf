# ==========================================================================================
# The NODES that Karpenter launches: their own IAM role and their way into the cluster.
# A separate node role (not the system node group's role): another group of nodes = its own identity (md 8.5).
# ==========================================================================================

data "aws_iam_policy_document" "node_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"] # the EC2 instances (through the instance profile Karpenter creates)
    }
  }
}

resource "aws_iam_role" "node" {
  name               = "${var.cluster_name}-karpenter-node"
  assume_role_policy = data.aws_iam_policy_document.node_assume_role.json
}

# The same base policies as the system node group (md 8.2). Still NO AmazonEKS_CNI_Policy:
# the VPC CNI has its own Pod Identity role on every node (phase 3).
resource "aws_iam_role_policy_attachment" "node" {
  for_each = {
    worker   = "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy"
    ecr_pull = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryPullOnly"
    ssm      = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
  }

  role       = aws_iam_role.node.name
  policy_arn = each.value
}

# THE key difference to a managed node group (md 8.3): there EKS creates this entry by itself,
# for Karpenter nodes WE must. Without it the instances start in EC2 but never become Ready
# (the kubelet gets 401). Type EC2_LINUX: username system:node:<name>, group system:nodes;
# no access policy and no RBAC needed (Node Authorizer + NodeRestriction).
resource "aws_eks_access_entry" "node" {
  cluster_name  = var.cluster_name
  principal_arn = aws_iam_role.node.arn
  type          = "EC2_LINUX"
}

# Discovery: Karpenter picks the security groups for new nodes by this tag (EC2NodeClass
# securityGroupSelectorTerms). The subnets got the same tag in phase 1. This security group was
# created by EKS, not by Terraform, so the tag is added to it from the outside with aws_ec2_tag.
resource "aws_ec2_tag" "cluster_security_group_discovery" {
  resource_id = var.cluster_security_group_id
  key         = "karpenter.sh/discovery"
  value       = var.cluster_name
}