variable "settings" {
  description = "Argo CD chart version, the repo, branch and folder of the project's Application manifests, and the project's extra denied namespaces (the root's var.gitops)."
  type = object({
    argo_cd_chart_version   = string
    repo_url                = string
    revision                = string
    path                    = string
    extra_denied_namespaces = list(string) # the root's default ([]) already applied
  })
}
variable "monitoring" {
  description = "Observability is on: Argo CD's metrics, a ServiceMonitor and the ArgoCdApp* alerts (the CRDs exist only then)."
  type        = bool
  default     = false
}
