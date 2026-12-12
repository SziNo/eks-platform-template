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
  # Cluster admins = the people from tfvars + the CI apply role (it applies terraform/platform/: Helm charts, CRDs, md 7.4).
  # A MAP with fixed keys, not a set: the CI role ARN is "known after apply" until the first apply,
  # and for_each KEYS must be known at plan time (values may be unknown). md 7.6
  #
  # Example. With this in terraform.tfvars:
  #   cluster_admin_principal_arns = ["arn:aws:iam::362099375729:user/szino1848@gmail.com"]
  #
  # the two maps before merge():
  #   { "arn:aws:iam::362099375729:user/szino1848@gmail.com" = "arn:aws:iam::362099375729:user/szino1848@gmail.com" }
  #   { "gha-apply" = (known after apply) }       # after the first apply: "arn:aws:iam::362099375729:role/szino-project-gha-apply"
  #
  # local.cluster_admins after merge():
  #   {
  #     "arn:aws:iam::362099375729:user/szino1848@gmail.com" = "arn:aws:iam::362099375729:user/szino1848@gmail.com"
  #     "gha-apply"                                          = (known after apply)
  #   }
  #
  # The resource addresses come from the KEYS (both known at plan time):
  #   aws_eks_access_entry.admin["arn:aws:iam::362099375729:user/szino1848@gmail.com"]
  #   aws_eks_access_entry.admin["gha-apply"]
  # The principal_arn comes from the VALUES (each.value), which may still be unknown during plan.
  cluster_admins = merge(
    { for arn in var.cluster_admin_principal_arns : arn => arn }, # people: key = the ARN (known from tfvars)
    { gha-apply = module.github_oidc.role_arns["apply"] },        # CI: fixed key, the ARN (value) is not known yet
  )
  # NOT here on purpose: the plan role (read-only on PRs) and the ecr-push role (images only) get no cluster access
}

# ---------- Cluster admins: people from tfvars + the CI apply role ----------
resource "aws_eks_access_entry" "admin" {
  for_each = local.cluster_admins

  cluster_name  = module.eks.cluster_name
  principal_arn = each.value # the map VALUE is the ARN (the key is only the address)
  type          = "STANDARD" # a person or CI (EC2_LINUX would be a node)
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