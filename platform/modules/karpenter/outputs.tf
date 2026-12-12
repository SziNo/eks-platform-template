output "node_role_name" {
  description = "IAM role of the Karpenter nodes (the EC2NodeClass refers to it by NAME)."
  value       = aws_iam_role.node.name
}