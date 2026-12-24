# ==========================================================================================
# The project's AppProject and ApplicationSet, from the local chart in charts/gitops-apps.
# A local chart, not kubernetes_manifest: the CRDs (AppProject, ApplicationSet) only exist after the
# Argo CD release, in the same apply (the same reason as karpenter-nodes).
#
# Destroy: the Applications have a finalizer (their resources are deleted first), and only a running
# Argo CD can remove it. So teardown.sh deletes the ApplicationSet and waits BEFORE Terraform destroys Argo CD.
#
# Chart changes: like karpenter-nodes, the hash of the chart's files goes into the values (chartHash), because
# the helm provider sees a change of a local chart only through a new Chart.yaml version.
# ==========================================================================================

locals {
  apps_chart_dir  = "${path.module}/charts/gitops-apps"
  apps_chart_hash = sha1(join("", [for f in fileset(local.apps_chart_dir, "**") : filesha1("${local.apps_chart_dir}/${f}")]))

  # The platform's namespaces (teardown.sh KEEP_NAMESPACES + argocd): no application may deploy into them
  platform_namespaces = ["default", "kube-system", "kube-public", "kube-node-lease", "gateway", "envoy-gateway-system", "monitoring", local.namespace]

  # + the project's own (e.g. external-secrets): an app folder of that name would otherwise deploy into it.
  # distinct: a name listed twice would be harmless, but a clean list reads better in the AppProject.
  denied_namespaces = distinct(concat(local.platform_namespaces, var.settings.extra_denied_namespaces))
}

resource "helm_release" "apps" {
  name      = "gitops-apps"
  chart     = local.apps_chart_dir # a local folder instead of a repository
  namespace = kubernetes_namespace_v1.this.metadata[0].name

  values = [yamlencode({
    chartHash        = local.apps_chart_hash # only to trigger an upgrade (see above)
    repoURL          = var.settings.repo_url
    revision         = var.settings.revision
    path             = var.settings.path
    deniedNamespaces = local.denied_namespaces
  })]

  depends_on = [helm_release.argo_cd] # the CRDs come with it
}