# CI needs the URLs (docker push <url>:<tag>), the ecr-push role needs the ARNs (least privilege: only these repos)
output "repository_urls" {
  description = "Repository name => repository URL (for docker push / image references)."
  value       = { for k, r in aws_ecr_repository.this : k => r.repository_url }
}

output "repository_arns" {
  description = "ARNs of the repositories (the ecr-push role may push only to these)."
  value       = [for r in aws_ecr_repository.this : r.arn]
}