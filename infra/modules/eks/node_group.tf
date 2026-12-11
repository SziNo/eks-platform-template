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

  # Name tag on the EC2 instances, so they are easy to find in the console
  tag_specifications {
    resource_type = "instance"
    tags = {
      Name = "${var.cluster_name}-system"
    }
  }
}