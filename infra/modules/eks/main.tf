# ==========================================================================================
# Control plane logs. EKS would create this log group by itself, but then with
# "never expire" retention, and a `terraform destroy` would leave it behind (and it keeps costing money).
# Created here first, with the exact name EKS uses, so Terraform owns it and deletes it.
# ==========================================================================================
resource "aws_cloudwatch_log_group" "cluster" {
  name              = "/aws/eks/${var.cluster_name}/cluster"
  retention_in_days = var.cluster_log_retention_days
}

# ==========================================================================================
# The EKS cluster (control plane)
# ==========================================================================================
resource "aws_eks_cluster" "this" {
  name     = var.cluster_name
  version  = var.kubernetes_version
  role_arn = aws_iam_role.cluster.arn # the cluster IAM role (md 6.1)

  vpc_config {
    # The control plane's network interfaces go into the PRIVATE subnets (phase 1)
    subnet_ids = var.private_subnet_ids

    # Private endpoint: nodes and pods inside the VPC reach the API without leaving the VPC
    endpoint_private_access = true
    # Public endpoint: so kubectl works from my machine, but ONLY from the listed IPs (md 15.1)
    endpoint_public_access = true
    public_access_cidrs    = var.public_access_cidrs
  }

  access_config {
    # Access entries only, no aws-auth ConfigMap (md 7.5)
    authentication_mode = "API"
    # No "hidden" admin for whoever creates the cluster (not in the state); admins come from a list (md 7.6)
    bootstrap_cluster_creator_admin_permissions = false
  }

  # Do not install the self-managed vpc-cni, coredns and kube-proxy: in phase 3 they come as
  # EKS managed addons (versioned by AWS, the VPC CNI with its own Pod Identity role, md 9.6)
  bootstrap_self_managed_addons = false

  # STANDARD: when standard support ends, EKS upgrades the cluster instead of moving it to the
  # (more expensive) extended support
  upgrade_policy {
    support_type = "STANDARD"
  }

  # Audit log: who did what on the Kubernetes side (md 14.3); authenticator: which IAM identity logged in
  enabled_cluster_log_types = var.cluster_log_types

  # Hidden dependencies (md: depends_on only when nothing references them):
  # - the role must have its policy BEFORE the cluster is created, and keep it while the cluster is deleted
  # - the log group must exist before EKS starts writing logs (otherwise EKS creates its own)
  depends_on = [
    aws_iam_role_policy_attachment.cluster,
    aws_cloudwatch_log_group.cluster,
  ]
}