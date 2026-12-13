# ==========================================================================================
# Pod Identity (md 9.3): bridge 4, a ServiceAccount gets its own IAM role.
# Here: the roles of the EKS addons that call AWS. The addons and their associations: addons.tf.
#
# The roles come from the shared module (terraform/modules/pod-identity-role): the same generic trust
# as every other Pod Identity role in the repo (md 9.3, 13.3). WHO gets a role is decided by the
# association; for addons it is the addon's own pod_identity_association block, so association = null.
# ==========================================================================================

locals {
  # The addons that call AWS: name => their ServiceAccount + AWS managed policies.
  # A new addon with AWS rights = a new line here (md 13.3).
  addon_pod_roles = {
    vpc-cni = {
      service_account     = "aws-node"                                       # the VPC CNI DaemonSet in kube-system
      managed_policy_arns = ["arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"] # ENIs and IPs for the pods (NOT on the node role, md 9.6)
    }
    ebs-csi = {
      service_account     = "ebs-csi-controller-sa"                                           # the EBS CSI controller in kube-system
      managed_policy_arns = ["arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"] # create/attach EBS volumes for PVCs
    }
  }
}

# Module-level for_each: one module instance (= one role) per addon.
# References: module.addon_role["vpc-cni"].role_arn
module "addon_role" {
  source   = "../../../modules/pod-identity-role" # terraform/modules/, shared by several roots
  for_each = local.addon_pod_roles

  name = "${var.cluster_name}-${each.key}" # e.g. szino-project-eks-vpc-cni

  permissions = {
    managed_policy_arns = each.value.managed_policy_arns # AWS managed: only attached, not created
  }

  # The addon links the role itself (pod_identity_association block in addons.tf)
  association = null
}