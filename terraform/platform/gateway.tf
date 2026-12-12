# ==========================================================================================
# Gateway API with Envoy Gateway (md 13.5): the successor of Ingress.
# Envoy Gateway needs ONLY Kubernetes rights (RBAC, from its chart), NO IAM role:
# it does not call AWS. It creates a LoadBalancer Service for its Envoy proxy, and the
# AWS Load Balancer Controller turns that Service into an NLB (md 11.1).
# Alternative considered: the LB Controller's own Gateway API support (ALB) -> see notes.
# ==========================================================================================

# The controller, and the Gateway API CRDs (GatewayClass, Gateway, HTTPRoute ...) come with this chart
resource "helm_release" "envoy_gateway" {
  name             = "envoy-gateway"
  repository       = "oci://docker.io/envoyproxy" # OCI registry on Docker Hub
  chart            = "gateway-helm"
  version          = var.envoy_gateway_chart_version
  namespace        = "envoy-gateway-system"
  create_namespace = true

  # The LB Controller must exist before the Envoy proxy Service appears (it creates the NLB), and on
  # destroy it must still be there to delete the NLB. Otherwise the NLB is orphaned and keeps costing money.
  depends_on = [module.lb_controller]
}

# Our EnvoyProxy (NLB settings), GatewayClass and Gateway, from the local chart in charts/platform-gateway.
# A local chart, not kubernetes_manifest: the CRDs only exist after the release above (same reason as Karpenter).
resource "helm_release" "platform_gateway" {
  name             = "platform-gateway"
  chart            = "${path.module}/charts/platform-gateway"
  namespace        = "gateway" # the platform team's namespace: the Gateway and its Envoy proxy live here
  create_namespace = true

  values = [yamlencode({
    gatewayName = var.gateway.name
    scheme      = var.gateway.scheme

    # Project namespaces need this label to attach HTTPRoutes (md 13.6), e.g.:
    #   kubectl label namespace helpdesk gateway-access=true
    allowedRoutesLabel = {
      key   = "gateway-access"
      value = "true"
    }
  })]

  depends_on = [helm_release.envoy_gateway] # the Gateway API and EnvoyProxy CRDs come with it
}