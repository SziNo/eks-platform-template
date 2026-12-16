output "namespace" {
  description = "The namespace of Argo CD."
  value       = kubernetes_namespace_v1.this.metadata[0].name
}

output "server_service" {
  description = "The Service of the Argo CD UI and API (<release>-argocd-server; port 80, plain HTTP: server.insecure)."
  value       = "${helm_release.argo_cd.name}-argocd-server"
}