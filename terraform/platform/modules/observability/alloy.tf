# ==========================================================================================
# Alloy: on every node (DaemonSet) it collects the logs of that node's pods and sends them to Loki.
# Static values: values/alloy.yaml. Its own configuration: config/pod-logs.alloy.
# ==========================================================================================

resource "helm_release" "alloy" {
  name       = "alloy"
  repository = "https://grafana.github.io/helm-charts"
  chart      = "alloy"
  version    = var.settings.alloy_chart_version
  namespace  = kubernetes_namespace_v1.this.metadata[0].name

  values = [
    file("${path.module}/values/alloy.yaml"),
    # The configuration file as a value: a multi-line text does not fit into a set
    yamlencode({ alloy = { configMap = { content = file("${path.module}/config/pod-logs.alloy") } } }),
  ]

  depends_on = [helm_release.loki] # its first logs go to Loki
}