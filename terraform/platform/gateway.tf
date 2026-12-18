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
  # It also deletes the NLB's security groups, a little later: teardown.sh deletes the Gateway first and
  # waits for that (live test 2026-12-14: without it they blocked the VPC delete).
  depends_on = [module.lb_controller]
}

# Our EnvoyProxy (NLB settings), GatewayClass and Gateway, from the local chart in charts/platform-gateway.
# The Envoy proxy itself (Deployment + LoadBalancer Service -> NLB) does NOT run in the Gateway's namespace:
# Envoy Gateway runs it in its own, envoy-gateway-system (seen in the live test 2026-12-14). Find it with
#   kubectl get deploy,svc -A -l gateway.envoyproxy.io/owning-gateway-name=public
# A local chart, not kubernetes_manifest: the CRDs only exist after the release above (same reason as Karpenter).
# chartHash: the helm provider sees a change of a LOCAL chart only through a new Chart.yaml version, so the hash of
# its files goes into the values (live test 2, notes "Problem 3"; the same in modules/karpenter and modules/gitops).
locals {
  gateway_chart_dir  = "${path.module}/charts/platform-gateway"
  gateway_chart_hash = sha1(join("", [for f in fileset(local.gateway_chart_dir, "**") : filesha1("${local.gateway_chart_dir}/${f}")]))
}

resource "helm_release" "platform_gateway" {
  name             = "platform-gateway"
  chart            = local.gateway_chart_dir
  namespace        = "gateway" # the platform team's namespace: the Gateway lives here (its Envoy proxy does not)
  create_namespace = true

  values = [yamlencode({
    chartHash   = local.gateway_chart_hash # unused by the templates: only to trigger an upgrade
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