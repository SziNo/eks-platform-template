# ==========================================================================================
# kube-prometheus-stack: the Prometheus operator, Prometheus, Alertmanager, Grafana, node-exporter,
# kube-state-metrics. The chart also installs the operator's CRDs (Prometheus, ServiceMonitor, ...).
# Static values: values/kube-prometheus-stack.yaml (testable with helm template, without a cluster).
# The caller can add values (var.extra_values): a project or a template built on this one, without editing this file.
# ==========================================================================================

resource "helm_release" "kube_prometheus_stack" {
  name       = "kube-prometheus-stack"
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "kube-prometheus-stack"
  version    = var.settings.kube_prometheus_stack_chart_version
  namespace  = kubernetes_namespace_v1.this.metadata[0].name

  # The module's values first, then the caller's (a later value wins; a list is replaced, not merged)
  values = concat([file("${path.module}/values/kube-prometheus-stack.yaml")], var.extra_values)

  set = [
    { name = "prometheus.prometheusSpec.retention", value = "${var.settings.retention_days}d" },
    # A second limit: the volume never fills up, even if a lot of metrics come in (85 % of the volume)
    { name = "prometheus.prometheusSpec.retentionSize", value = "${floor(var.settings.prometheus_volume_gi * 0.85)}GB" },
    { name = "prometheus.prometheusSpec.storageSpec.volumeClaimTemplate.spec.resources.requests.storage", value = "${var.settings.prometheus_volume_gi}Gi" },
  ]

  timeout = 900 # a Karpenter node starts first (1-2 minutes), then the images are pulled

  depends_on = [kubernetes_secret_v1.grafana_admin] # Grafana reads it at its first start
}