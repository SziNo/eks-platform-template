output "role_arn" {
  description = "IAM role of the controller (Pod Identity)."
  value       = module.role.role_arn # an output of a child module: module.<name>.<output>
}

output "helm_release_name" {
  description = "Helm release name (other releases that need load balancers depend on it)."
  value       = helm_release.this.name
}