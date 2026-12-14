locals {
  # Which disk holds the container images depends on the OS:
  # - Bottlerocket: /dev/xvda is only the (small) OS volume, images go to the DATA volume /dev/xvdb
  # - Amazon Linux 2023: everything is on the root volume /dev/xvda
  # Resizing the wrong device would fail silently: the image volume would simply stay small.
  system_data_device = startswith(var.system_node_group.ami_type, "BOTTLEROCKET") ? "/dev/xvdb" : "/dev/xvda"
}

# ==========================================================================================
# Launch template for the system node group: only what the managed node group cannot set itself.
# NOT set here on purpose:
#   - image_id: EKS picks the right AMI from the node group's ami_type (and updates it)
#   - iam_instance_profile: the managed node group creates it from node_role_arn (setting it here is an error)
# ==========================================================================================
resource "aws_launch_template" "system" {
  name_prefix = "${var.cluster_name}-system-"

  # Protect the node role from the pods (md 8.4):
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required" # IMDSv2 only: metadata needs a session token (protects against SSRF)
    http_put_response_hop_limit = 1          # the token response cannot reach the containers (one hop further away)
    # Both are needed together: with IMDSv1 a pod could read the metadata without a token, and the hop limit would not help.
    # The Pod Identity agent and the VPC CNI run on hostNetwork, so they still reach IMDS (md 8.4, 9.3).
  }

  # The volume for container images: gp3 (cheaper and faster than gp2), encrypted at rest
  block_device_mappings {
    device_name = local.system_data_device

    ebs {
      volume_size           = var.system_node_group.disk_size_gb
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  # Tags on what the node group LAUNCHES from this template: the EC2 instances and their volumes.
  # The provider's default_tags reach only the launch template itself, not the instances started from it
  # (live test 2026-12-14: the system nodes had no Project / Owner tag). Name: easy to find in the console.
  tag_specifications {
    resource_type = "instance"
    tags          = merge(var.resource_tags, { Name = "${var.cluster_name}-system" })
  }

  tag_specifications {
    resource_type = "volume"
    tags          = var.resource_tags # the OS volume and the data volume of every node
  }
}

# ==========================================================================================
# System managed node group (md 8.5): a small, fixed group for the platform components.
# Karpenter cannot run on nodes it launches itself (chicken-and-egg, md 13.4), so it runs here.
#
# Its node access entry (type EC2_LINUX -> system:nodes) is created by EKS AUTOMATICALLY for a
# managed node group (md 8.3). Karpenter nodes in phase 5 will need one created by us.
# ==========================================================================================
resource "aws_eks_node_group" "system" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "system"
  node_role_arn   = module.node_role.role_arn # every node in the group gets this role, also the ones started later (md 8.5)
  subnet_ids      = var.private_subnet_ids

  # Bottlerocket: a minimal, container-only OS (read-only root, no package manager, SELinux).
  # Smaller attack surface; debugging goes through SSM into its control/admin container.
  ami_type       = var.system_node_group.ami_type
  capacity_type  = "ON_DEMAND" # system nodes must not disappear like spot instances
  instance_types = var.system_node_group.instance_types

  scaling_config {
    min_size     = var.system_node_group.min_size
    desired_size = var.system_node_group.desired_size
    max_size     = var.system_node_group.max_size
  }

  # During an upgrade at most one node is replaced at a time
  update_config {
    max_unavailable = 1
  }

  launch_template {
    id      = aws_launch_template.system.id
    version = aws_launch_template.system.latest_version # a launch template change rolls out new nodes
  }

  # Kubernetes label on every node: platform components can be pinned here with a nodeSelector
  labels = {
    "node-role" = "system"
  }

  depends_on = [
    # Hidden dependency: the nodes need their policies to join the cluster, and on delete
    # the policies must stay until the nodes are gone. The role_arn reference above waits only
    # for the role, so the whole module (with its policy attachments).
    module.node_role,
    # The CNI (with its Pod Identity role), the Pod Identity agent and kube-proxy must exist BEFORE the nodes,
    # otherwise the nodes start without a CNI and stay NotReady (see addons.tf)
    aws_eks_addon.before_compute,
  ]
}