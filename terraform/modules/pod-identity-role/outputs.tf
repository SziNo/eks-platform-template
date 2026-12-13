# Outputs of the pod-identity-role module.

output "role_arn" {
  description = "ARN of the role (e.g. for an EKS add-on's pod_identity_association block)."
  value       = aws_iam_role.this.arn
}

output "role_name" {
  description = "Name of the role (e.g. to attach more policies outside the module)."
  value       = aws_iam_role.this.name
}