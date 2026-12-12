output "role_arns" {
  description = "CI role name => ARN. Goes into the workflows as role-to-assume (GitHub repository variables, phase 6)."
  value       = { for k, r in aws_iam_role.ci : k => r.arn }
}

output "oidc_provider_arn" {
  description = "ARN of the GitHub OIDC provider (created or looked up)."
  value       = local.oidc_provider_arn
}