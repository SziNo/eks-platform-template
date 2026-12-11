# ==========================================================================================
# Cluster IAM role (md 6.1): the role that the EKS SERVICE assumes, to work in my VPC
# (e.g. it creates network interfaces for the control plane in the private subnets).
# Created once with the cluster; nothing to do with it afterwards.
# ==========================================================================================

# Trust policy = WHO can assume the role (md 4.2): only the EKS service
data "aws_iam_policy_document" "cluster_assume_role" {
  statement {
    # sts:TagSession: needed by newer EKS features (e.g. Auto Mode); harmless for a normal cluster (md 6.1)
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"             # an AWS service principal (md 4.1)
      identifiers = ["eks.amazonaws.com"] # the EKS control plane
    }
  }
}

resource "aws_iam_role" "cluster" {
  name               = "${var.cluster_name}-cluster"
  assume_role_policy = data.aws_iam_policy_document.cluster_assume_role.json
}

# Permission policy = WHAT it can do: an AWS managed policy, only attached (md 4.3)
resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

# ==========================================================================================
# Node IAM role (md 8.2): the role of the EC2 instances in the system managed node group.
# The kubelet and the container runtime use it (join the cluster, pull images), NOT the pods:
# pods get their own roles with Pod Identity (md 9), and IMDS hop limit 1 keeps them away from this one.
# ==========================================================================================

# Trust policy: only EC2 instances can assume it (through the instance profile)
data "aws_iam_policy_document" "node_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "node" {
  name               = "${var.cluster_name}-node"
  assume_role_policy = data.aws_iam_policy_document.node_assume_role.json
}

# Only what the NODE itself needs (md 12.3: "node role or pod role? Pod role, almost always").
# NOT here: AmazonEKS_CNI_Policy. The VPC CNI gets its own role with Pod Identity in phase 3 (md 9.6).
resource "aws_iam_role_policy_attachment" "node" {
  # Map with readable keys (not the ARNs): the resource addresses stay short and stable,
  # e.g. module.eks.aws_iam_role_policy_attachment.node["ecr_pull"]
  for_each = {
    worker   = "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy"          # join the cluster, Pod Identity agent
    ecr_pull = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryPullOnly" # pull images only (narrower than ReadOnly)
    ssm      = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"       # SSM Session Manager: shell on the node without SSH
  }

  role       = aws_iam_role.node.name
  policy_arn = each.value
}