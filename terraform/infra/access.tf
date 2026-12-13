# ==========================================================================================
# Cluster access: who can enter the cluster (access entry) and what they can do there
# (access policy). md 7. Without these, nobody can use kubectl: bootstrap_cluster_creator_admin_permissions
# is false, so not even the creator of the cluster is an admin.
#
#   no access entry       -> 401 Unauthorized ("You must be logged in to the server")
#   entry, weak policy    -> 403 Forbidden    ("cannot list resource ...")
#
# NOT here: the node access entries. EKS creates them for the managed node group (md 8.3);
# Karpenter nodes get theirs in phase 5.
# ==========================================================================================

locals {
  # Cluster admins = the people from tfvars. Key = value = the ARN (known from tfvars, so usable as a for_each key).
  #
  # NOT here, on purpose (phase 6, decision A):
  #   - the CI apply role: the EKS endpoint accepts only our own IP (public_access_cidrs), so a GitHub runner
  #     cannot reach the Kubernetes API anyway; terraform/platform is applied locally. Least privilege: no
  #     cluster rights for a role that does not use them. Until phase 6 it was merged in here with a FIXED
  #     map key ("gha-apply"), because its ARN is "known after apply" and for_each keys must be known at
  #     plan time (md 7.6, notes phase 4). To give CI cluster access again (endpoint options B/C, notes
  #     phase 6), add it back the same way.
  #   - the plan role (read-only on PRs) and the ecr-push role (images only)
  cluster_admins = { for arn in var.cluster_admin_principal_arns : arn => arn }
}

# ---------- Cluster admins: people from tfvars ----------
resource "aws_eks_access_entry" "admin" {
  for_each = local.cluster_admins

  cluster_name  = module.eks.cluster_name
  principal_arn = each.value # the map VALUE is the ARN (the key is only the address)
  type          = "STANDARD" # a person (EC2_LINUX would be a node)
}

resource "aws_eks_access_policy_association" "admin" {
  for_each = local.cluster_admins

  cluster_name = module.eks.cluster_name
  # Referencing the entry (not just each.value): Terraform creates the entry first, then the association
  principal_arn = aws_eks_access_entry.admin[each.key].principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy" # ~ cluster-admin (md 7.2)

  access_scope {
    type = "cluster" # everywhere in the cluster
  }
}

# ---------- Team developers: 'edit' only in their own namespaces (md 7.2, 7.4) ----------
# Finer rights (e.g. HTTPRoutes yes, Gateways no) need kubernetes_groups + RBAC instead (md 7.3, 13.6).
resource "aws_eks_access_entry" "editor" {
  for_each = var.namespace_editors

  cluster_name  = module.eks.cluster_name
  principal_arn = each.value.principal_arn
  type          = "STANDARD"
}

resource "aws_eks_access_policy_association" "editor" {
  for_each = var.namespace_editors

  cluster_name  = module.eks.cluster_name
  principal_arn = aws_eks_access_entry.editor[each.key].principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSEditPolicy" # ~ edit: objects yes, RBAC no

  access_scope {
    type       = "namespace"
    namespaces = each.value.namespaces # anywhere else: 403 Forbidden
  }
}