# ==========================================================================================
# The project's AppProject and ApplicationSet, from the local chart in charts/gitops-apps.
# A local chart, not kubernetes_manifest: the CRDs (AppProject, ApplicationSet) only exist after the
# Argo CD release, in the same apply (the same reason as karpenter-nodes).
#
# Destroy: the Applications have a finalizer (their resources are deleted first), and only a running
# Argo CD can remove it. So teardown.sh deletes the ApplicationSet and waits BEFORE Terraform destroys Argo CD.
# ==========================================================================================

locals {
  # The platform's namespaces (teardown.sh KEEP_NAMESPACES + argocd): no application may deploy into them
  platform_namespaces = ["default", "kube-system", "kube-public", "kube-node-lease", "gateway", "envoy-gateway-system", "monitoring", local.namespace]
}

resource "helm_release" "apps" {
  name      = "gitops-apps"
  chart     = "${path.module}/charts/gitops-apps" # a local folder instead of a repository
  namespace = kubernetes_namespace_v1.this.metadata[0].name

  values = [yamlencode({
    repoURL          = var.settings.repo_url
    revision         = var.settings.revision
    path             = var.settings.path
    deniedNamespaces = local.platform_namespaces
  })]

  depends_on = [helm_release.argo_cd] # the CRDs come with it
}