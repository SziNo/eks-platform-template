# ==========================================================================================
# The NODES that Karpenter launches: their own IAM role and their way into the cluster.
# A separate node role (not the system node group's role): another group of nodes = its own identity (md 8.5).
# ==========================================================================================

# From the shared module: trust (ec2.amazonaws.com) + the same base policies as the system node group
# (md 8.2), still NO AmazonEKS_CNI_Policy: the VPC CNI has its own Pod Identity role on every node (phase 3).
module "node_role" {
  source = "../../../modules/node-role" # terraform/modules/, shared by several roots

  name              = "${var.cluster_name}-karpenter-node"
  extra_policy_arns = [] # only the base policies

  # THE key difference to a managed node group (md 8.3): there EKS creates the EC2_LINUX access entry
  # by itself, for Karpenter nodes WE must. Without it the instances start in EC2 but never become Ready
  # (the kubelet gets 401).
  access_entry = {
    cluster_name = var.cluster_name
  }
}

# Discovery: Karpenter picks the security groups for new nodes by this tag (EC2NodeClass
# securityGroupSelectorTerms). The subnets got the same tag in phase 1. This security group was
# created by EKS, not by Terraform, so the tag is added to it from the outside with aws_ec2_tag.
resource "aws_ec2_tag" "cluster_security_group_discovery" {
  resource_id = var.cluster_security_group_id
  key         = "karpenter.sh/discovery"
  value       = var.cluster_name
}