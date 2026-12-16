# ==========================================================================================
# Loki: the log store. One pod (SingleBinary), the logs on its gp3 volume.
# Alloy (alloy.tf) sends the logs here; Grafana (values/kube-prometheus-stack.yaml) reads them:
# http://loki.monitoring.svc.cluster.local:3100
# Static values: values/loki.yaml (testable with helm template, without a cluster).
# ==========================================================================================

resource "helm_release" "loki" {
  name       = "loki"
  repository = "https://grafana.github.io/helm-charts"
  chart      = "loki"
  version    = var.settings.loki_chart_version
  namespace  = kubernetes_namespace_v1.this.metadata[0].name

  values = [file("${path.module}/values/loki.yaml")]

  set = [
    # Loki counts the retention in hours (2 days = 48h); the compactor deletes what is older
    { name = "loki.limits_config.retention_period", value = "${var.settings.retention_days * 24}h" },
    { name = "singleBinary.persistence.size", value = "${var.settings.loki_volume_gi}Gi" },
  ]

  timeout = 900 # like Prometheus: a Karpenter node may have to start first
}