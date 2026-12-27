# ==========================================================================================
# GitOps (phase 9): Argo CD deploys the PROJECT's applications from git (settings.repo_url, settings.path).
# The platform itself (LB controller, Karpenter, Gateway, observability) stays in Terraform.
# On Karpenter nodes: the two t3.medium system nodes have no room (at most 17 pods per node).
#
#   main.tf           the namespace and Argo CD itself (Helm)
#   values/argo-cd.yaml  what differs from the chart defaults
#   apps.tf           the AppProject and the ApplicationSet (local chart charts/gitops-apps)
#   charts/gitops-apps   one Argo CD Application per folder of settings.path, all in the AppProject "project"
# ==========================================================================================

locals {
  namespace = "argocd"

  # argocd_app_info has one series per Application, with its sync_status and health_status as labels.
  # 30 minutes: longer than any first sync of a fresh lab (RDS, a CloudFront distribution), shorter than a forgotten
  # afternoon. The ApplicationSet retries without a count limit: these alerts are what makes a stuck app visible.
  argo_cd_monitoring = {
    controller = {
      metrics = {
        enabled        = true
        serviceMonitor = { enabled = true }
        rules = {
          enabled = true
          spec = [
            {
              alert  = "ArgoCdAppNotSynced"
              expr   = "max by (name, sync_status) (argocd_app_info{sync_status!=\"Synced\"}) > 0"
              "for"  = "30m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "Argo CD application {{ $labels.name }} is {{ $labels.sync_status }} for 30 minutes"
                description = "Its syncs keep failing (they are retried without a limit). kubectl -n argocd get application {{ $labels.name }} -o yaml: status.operationState.message says why."
              }
            },
            {
              alert  = "ArgoCdAppUnhealthy"
              expr   = "max by (name, health_status) (argocd_app_info{health_status!=\"Healthy\"}) > 0"
              "for"  = "30m"
              labels = { severity = "warning" }
              annotations = {
                summary     = "Argo CD application {{ $labels.name }} is {{ $labels.health_status }} for 30 minutes"
                description = "A resource of it is not healthy (a pod that does not start, a Job that failed). kubectl -n argocd get application {{ $labels.name }} -o jsonpath='{.status.resources}' lists them."
              }
            },
          ]
        }
      }
    }
  }
}

resource "kubernetes_namespace_v1" "this" {
  metadata {
    name = local.namespace
    # No gateway-access label: the Argo CD UI is not published through the public Gateway (kubectl port-forward)
  }
}

resource "helm_release" "argo_cd" {
  name       = "argo-cd"
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argo-cd"
  version    = var.settings.argo_cd_chart_version
  namespace  = kubernetes_namespace_v1.this.metadata[0].name

  # With observability: the application controller's metrics, a ServiceMonitor for Prometheus, and two alerts.
  # Without it the CRDs (ServiceMonitor, PrometheusRule) do not exist, and the chart would fail to install.
  values = concat(
    [file("${path.module}/values/argo-cd.yaml")],
    var.monitoring ? [yamlencode(local.argo_cd_monitoring)] : [],
  )

  timeout = 900 # a Karpenter node may have to start first (1-2 minutes), then the images are pulled
}