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

  values = [file("${path.module}/values/argo-cd.yaml")]

  timeout = 900 # a Karpenter node may have to start first (1-2 minutes), then the images are pulled
}