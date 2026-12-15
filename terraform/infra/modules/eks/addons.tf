# ==========================================================================================
# EKS managed addons (md 9.6): AWS manages their installation and version; the Kubernetes side
# (ServiceAccount, RBAC) comes with the addon. The AWS side (IAM role) is ours: pod_identity.tf.
#
# ORDER MATTERS, and a plan cannot show it (bootstrap_self_managed_addons = false, no CNI policy on the node role):
#   1. BEFORE the node group: DaemonSets, "ready" even with 0 nodes. Without the CNI the nodes stay NotReady.
#   2. the node group (node_group.tf depends on group 1)
#   3. AFTER the node group: Deployments, they need nodes, otherwise the addon is DEGRADED and Terraform times out.
# ==========================================================================================

locals {
  # pod_role = key in local.addon_pod_roles (pod_identity.tf), or null if the addon does not call AWS
  addons_before_compute = {
    eks-pod-identity-agent = { pod_role = null }      # the agent itself: its rights come from the node role (WorkerNodePolicy)
    vpc-cni                = { pod_role = "vpc-cni" } # pod IPs and ENIs: its own role (md 9.6)
    kube-proxy             = { pod_role = null }      # Service -> pod routing on each node, no AWS calls
  }

  addons_after_compute = {
    coredns            = { pod_role = null }      # DNS inside the cluster, no AWS calls
    aws-ebs-csi-driver = { pod_role = "ebs-csi" } # EBS volumes for PVCs: its own role (md 9.6)
    # CPU / memory of pods and nodes (the resource metrics API): what the HPA scales on, and kubectl top.
    # Always on, no toggle: one small pod. Karpenter does NOT need it (it works from pod requests).
    metrics-server = { pod_role = null } # no AWS calls
  }
}

# The newest addon version that is compatible with OUR Kubernetes version (decision A: always fresh,
# a new version shows up in the plan and has to be approved there).
data "aws_eks_addon_version" "this" {
  for_each = merge(local.addons_before_compute, local.addons_after_compute)

  addon_name = each.key
  # var.kubernetes_version, NOT aws_eks_cluster.this.version: the variable is known at plan time,
  # so the plan shows the real addon versions. The cluster attribute would be "known after apply"
  # (no cluster yet), and the data source would only be read during apply (same lesson as in the bootstrap).
  kubernetes_version = var.kubernetes_version
  most_recent        = true
}

# ---------- 1. Before the node group ----------
resource "aws_eks_addon" "before_compute" {
  for_each = local.addons_before_compute

  cluster_name  = aws_eks_cluster.this.name
  addon_name    = each.key
  addon_version = data.aws_eks_addon_version.this[each.key].version

  # If something with the same name already exists in the cluster, the addon takes it over instead of failing
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  # Only for addons with a pod_role: 0 or 1 association block (dynamic block, see notes)
  dynamic "pod_identity_association" {
    for_each = each.value.pod_role == null ? [] : [each.value.pod_role]

    content {
      role_arn        = module.addon_role[pod_identity_association.value].role_arn
      service_account = local.addon_pod_roles[pod_identity_association.value].service_account # fixed by AWS
    }
  }

  # The role's policy ATTACHMENTS must exist before the addon pods start (md 9.7): the role_arn
  # reference above only waits for the role itself. Without the CNI policy no node becomes Ready.
  depends_on = [module.addon_role]
}

# ---------- 3. After the node group ----------
resource "aws_eks_addon" "after_compute" {
  for_each = local.addons_after_compute

  cluster_name  = aws_eks_cluster.this.name
  addon_name    = each.key
  addon_version = data.aws_eks_addon_version.this[each.key].version

  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  # Only the EBS CSI driver gets settings: our tags on every volume it creates for a PVC. The provider's
  # default_tags never reach these volumes (the driver creates them, not Terraform). With the tags,
  # teardown.sh finds OUR leftover volumes, also in a shared AWS account.
  configuration_values = each.key == "aws-ebs-csi-driver" ? jsonencode({
    controller = { extraVolumeTags = var.resource_tags }
  }) : null

  dynamic "pod_identity_association" {
    for_each = each.value.pod_role == null ? [] : [each.value.pod_role]

    content {
      role_arn        = module.addon_role[pod_identity_association.value].role_arn
      service_account = local.addon_pod_roles[pod_identity_association.value].service_account
    }
  }

  # These run as Deployments: they need nodes to be scheduled on.
  # module.addon_role: the role's policy attachments before the pods start (md 9.7), as above.
  depends_on = [aws_eks_node_group.system, module.addon_role]
}