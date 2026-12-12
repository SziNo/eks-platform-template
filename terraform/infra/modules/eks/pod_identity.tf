# ==========================================================================================
# Pod Identity (md 9.3): bridge 4, a ServiceAccount gets its own IAM role.
# Here: the roles of the EKS addons that call AWS. The addons and their associations: addons.tf.
# ==========================================================================================

# One GENERIC trust policy for every Pod Identity role (md 9.3, 13.3).
# Nothing cluster-specific in it, so the same role could even be used in several clusters.
# WHO gets the role is NOT decided here (unlike IRSA's `sub` condition, md 9.2), but by the
# association: cluster + namespace + ServiceAccount -> role.
data "aws_iam_policy_document" "pod_identity_assume_role" {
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

locals {
  # The addons that call AWS: name => their ServiceAccount + ONE AWS managed policy.
  # A new addon with AWS rights = a new line here (md 13.3).
  addon_pod_roles = {
    vpc-cni = {
      service_account = "aws-node"                                     # the VPC CNI DaemonSet in kube-system
      policy_arn      = "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy" # ENIs and IPs for the pods (NOT on the node role, md 9.6)
    }
    ebs-csi = {
      service_account = "ebs-csi-controller-sa"                                         # the EBS CSI controller in kube-system
      policy_arn      = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy" # create/attach EBS volumes for PVCs
    }
  }
}

resource "aws_iam_role" "addon" {
  for_each = local.addon_pod_roles

  name               = "${var.cluster_name}-${each.key}" # e.g. szino-project-eks-vpc-cni
  assume_role_policy = data.aws_iam_policy_document.pod_identity_assume_role.json
}

resource "aws_iam_role_policy_attachment" "addon" {
  for_each = local.addon_pod_roles

  role       = aws_iam_role.addon[each.key].name # same key => the role of the same addon
  policy_arn = each.value.policy_arn
}