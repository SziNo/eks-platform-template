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
# The kubelet and the container runtime use it (join the cluster, pull images), NOT the pods.
# From the shared module: trust (ec2.amazonaws.com) + the base node policies, NO AmazonEKS_CNI_Policy
# (the VPC CNI has its own Pod Identity role, md 9.6). The same module makes the Karpenter node role.
# ==========================================================================================
module "node_role" {
  source = "../../../modules/node-role" # terraform/modules/, shared by several roots

  name              = "${var.cluster_name}-node"
  extra_policy_arns = [] # the system nodes need only the base policies

  # A managed node group gets its EC2_LINUX access entry from EKS automatically (md 8.3)
  access_entry = null
}