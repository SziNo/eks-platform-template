output "cluster_name" {
  description = "Name of the EKS cluster."
  value       = module.eks.cluster_name
}

output "vpc_id" {
  description = "ID of the VPC."
  value       = module.network.vpc_id
}

# After apply: run this, then kubectl works (it writes an exec entry that calls `aws eks get-token`, md 7.1)
output "kubeconfig_command" {
  description = "Command that configures kubectl for this cluster."
  value       = "aws eks update-kubeconfig --name ${module.eks.cluster_name} --region ${var.region}"
}

output "ecr_repository_urls" {
  description = "ECR repository URLs by name (CI pushes images here, tagged with the commit SHA)."
  value       = module.ecr.repository_urls
}

# Phase 6: these go into GitHub repository variables, used as role-to-assume in the workflows
output "ci_role_arns" {
  description = "GitHub Actions role ARNs: plan (pull requests), apply (production environment), ecr-push (main)."
  value       = module.github_oidc.role_arns
}