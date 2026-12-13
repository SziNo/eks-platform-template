# Outputs of the node-role module.

output "role_arn" {
  description = "ARN of the node role (e.g. node_role_arn of a managed node group, iam:PassRole for Karpenter)."
  value       = aws_iam_role.this.arn
}

output "role_name" {
  description = "Name of the node role (e.g. the EC2NodeClass of Karpenter refers to it by NAME)."
  value       = aws_iam_role.this.name
}