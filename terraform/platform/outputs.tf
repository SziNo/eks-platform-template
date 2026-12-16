# ---------- Observability (phase 8): only if enable_observability = true, otherwise null ----------
output "grafana_admin_password" {
  description = "Grafana's admin password (user: admin): terraform output -raw grafana_admin_password"
  value       = var.enable_observability ? module.observability[0].grafana_admin_password : null
  sensitive   = true
}

output "grafana_port_forward" {
  description = "How to open Grafana: run this, then http://localhost:3000 (Grafana is not published through the Gateway)."
  value       = var.enable_observability ? "kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80" : null
}