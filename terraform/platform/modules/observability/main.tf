# ==========================================================================================
# Observability (phase 8): metrics (Prometheus), logs (Loki), dashboards (Grafana), log collection (Alloy).
# Everything in one namespace, on Karpenter nodes: the two t3.medium system nodes have no room
# (at most 17 pods per node with the VPC CNI).
#
#   main.tf        the namespace and the Grafana admin password
#   prometheus.tf  kube-prometheus-stack: Prometheus + operator, Alertmanager, Grafana, node-exporter, kube-state-metrics
#   loki.tf        Loki: the log store
#   alloy.tf       Alloy: collects the pods' logs on every node and sends them to Loki
# ==========================================================================================

locals {
  namespace = "monitoring"
}

resource "kubernetes_namespace_v1" "this" {
  metadata {
    name = local.namespace
    # No gateway-access label: nothing here is published through the public Gateway (Grafana: kubectl port-forward)
  }
}

# The Grafana admin password: generated here, never the chart's default (that one is in every tutorial)
resource "random_password" "grafana_admin" {
  length  = 24
  special = false # letters and digits only: no quoting trouble in a shell; 24 of them are still about 140 bits
}

# Grafana reads its admin user and password from this Secret (prometheus.tf: admin.existingSecret)
resource "kubernetes_secret_v1" "grafana_admin" {
  metadata {
    name      = "grafana-admin"
    namespace = kubernetes_namespace_v1.this.metadata[0].name
  }

  data = {
    admin-user     = "admin"
    admin-password = random_password.grafana_admin.result
  }
}