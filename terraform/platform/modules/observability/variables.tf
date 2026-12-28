variable "settings" {
  description = "Chart versions, retention and volume sizes (the root's var.observability)."
  type = object({
    kube_prometheus_stack_chart_version = string
    loki_chart_version                  = string
    alloy_chart_version                 = string
    retention_days                      = number
    prometheus_volume_gi                = number
    loki_volume_gi                      = number
  })
}

variable "extra_values" {
  description = "More kube-prometheus-stack values (YAML documents), applied after the module's own: a later value wins. For a project or a template built on this one (e.g. Prometheus' remote-write receiver, an Alertmanager route); [] for none."
  type        = list(string)
}