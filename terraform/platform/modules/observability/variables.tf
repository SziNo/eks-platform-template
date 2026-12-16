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