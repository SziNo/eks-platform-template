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

# ---------- GitOps (phase 9): only if enable_gitops = true, otherwise null ----------
output "argocd_admin_password_command" {
  description = "How to read Argo CD's admin password (user: admin). Argo CD generates it at its first start, so it is not in the Terraform state."
  value       = var.enable_gitops ? "kubectl -n ${module.gitops[0].namespace} get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo" : null
}

output "argocd_port_forward" {
  description = "How to open the Argo CD UI: run this, then http://localhost:8080 (Argo CD is not published through the Gateway)."
  value       = var.enable_gitops ? "kubectl -n ${module.gitops[0].namespace} port-forward svc/${module.gitops[0].server_service} 8080:80" : null
}