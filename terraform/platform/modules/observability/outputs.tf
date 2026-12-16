output "namespace" {
  description = "The namespace of the observability stack."
  value       = kubernetes_namespace_v1.this.metadata[0].name
}

output "grafana_admin_password" {
  description = "The Grafana admin password (user: admin)."
  value       = random_password.grafana_admin.result
  sensitive   = true
}