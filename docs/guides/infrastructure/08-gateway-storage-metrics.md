# 08. Gateway API, the gp3 StorageClass and metrics-server

Three small parts of the platform root that every application uses: the **entry point** for traffic, the default
**disk**, and the **metrics** the autoscaler needs.

## The problem

- **Traffic:** an application needs a public address, but a load balancer per application is expensive and every
  team would configure it differently. One shared entry point (a **Gateway**) owned by the platform, and routes
  (**HTTPRoutes**) owned by the applications, solve both. And not every namespace may attach a route to it.
- **Disk:** the EBS CSI driver (guide 04) can create volumes, but it creates no **StorageClass**. A PVC that names
  none gets the **default** one, and newer EKS clusters have no default at all.
- **Metrics:** a CPU-based HorizontalPodAutoscaler and `kubectl top` read the Kubernetes resource metrics API, which
  metrics-server serves.

## The pieces

| Piece                             | Where                                                            | Role                                         |
| --------------------------------- | ---------------------------------------------------------------- | -------------------------------------------- |
| Envoy Gateway (controller + CRDs) | `terraform/platform/gateway.tf` (`helm_release "envoy_gateway"`) | implements the Gateway API                   |
| EnvoyProxy, GatewayClass, Gateway | `terraform/platform/charts/platform-gateway/` (local chart)      | the NLB settings, the class, the entry point |
| the allowed-routes label          | `gateway-access=true` on a namespace                             | which namespaces may attach routes           |
| the gp3 StorageClass              | `terraform/platform/storage.tf`                                  | the default for every PVC                    |
| metrics-server                    | an EKS addon in the infra root (guide 04)                        | the resource metrics API                     |

## The picture

```mermaid
flowchart LR
    U((user)) --> NLB["NLB<br/>(created by the LB Controller, guide 06)"]
    NLB --> ENVOY["Envoy proxy pods<br/>namespace envoy-gateway-system"]
    subgraph GW["namespace gateway (platform)"]
        GATE["Gateway 'public'<br/>listener HTTP:80<br/>allowedRoutes: label gateway-access=true"]
    end
    subgraph APP["namespace backend (gateway-access=true)"]
        RT["HTTPRoute<br/>host / path"] --> SVC["Service"] --> POD["pods"]
    end
    ENVOY -. "configured by" .-> GATE
    RT -- "parentRef: public / gateway" --> GATE
    ENVOY --> SVC
```

| Object         | Owner           | Says                                                                  |
| -------------- | --------------- | --------------------------------------------------------------------- |
| `EnvoyProxy`   | platform        | how the proxy is deployed: 2 replicas, NLB annotations on its Service |
| `GatewayClass` | platform        | class `envoy` is implemented by Envoy Gateway                         |
| `Gateway`      | platform        | the entry point: listener, which namespaces may attach                |
| `HTTPRoute`    | the application | which host / path goes to which Service                               |

## How traffic gets in

Three questions are easy to mix up: what decides **where** a request goes inside the cluster, **how** the cluster is
reached at all, and **who** takes the traffic from the internet. They are three separate layers.

### Gateway API and Ingress

The Gateway API is the successor of the older **Ingress** API. Both have two halves: the **API** (Kubernetes objects
that describe what you want) and a **controller** (a program that does it).

| Ingress world                                   | Here (Gateway API)                                                    |
| ----------------------------------------------- | --------------------------------------------------------------------- |
| an `Ingress` object: host and path to a Service | an `HTTPRoute`: the same, owned by the application                    |
| the ingress controller's own Service            | the `Gateway` object: the shared entry point, owned by the platform   |
| a controller, e.g. ingress-nginx                | Envoy Gateway (the controller) and the Envoy proxy pods (the traffic) |
| timeouts, rewrites, WebSockets in annotations   | fields of the specification, the same on every implementation         |

Why the Gateway API: the **roles are split** (the platform owns the Gateway and its load balancer, an application only
its routes, and only from a namespace with `gateway-access=true`); the settings are **standard** instead of
controller-specific annotations; and it is **where Kubernetes is going**: the Ingress API is frozen, and ingress-nginx,
the most used controller, is no longer maintained.

### The NLB's two schemes

Envoy Gateway asks for a `Service` of type `LoadBalancer`; the LB Controller (guide 06) makes it an NLB. Whether that
NLB is reachable from the internet is one setting, `gateway.scheme` in `terraform/platform/terraform.tfvars`, which
becomes an annotation on the Service. It has nothing to do with the routing above: the HTTPRoutes work the same either
way.

| `gateway.scheme`            | The NLB                                 | Who calls it                                      | Used by                       |
| --------------------------- | --------------------------------------- | ------------------------------------------------- | ----------------------------- |
| `internet-facing` (default) | public addresses, in the public subnets | the users, directly                               | feedback-insights, timeledger |
| `internal`                  | private addresses only                  | something inside the VPC: CloudFront's VPC origin | helpdesk, dishpatch           |

With `internal`, nothing outside the VPC reaches the NLB: `smoke-test.sh` calls it from a pod for this reason.

### CloudFront and its VPC origin: the public door

With an internal NLB, the internet-facing part is **CloudFront**. It runs on AWS's edge, outside the VPC, ends HTTPS,
adds the security headers, and sends each request where it belongs: the static frontend to S3 (through an origin
access control, the bucket stays private), the API to a **VPC origin**. A VPC origin is CloudFront's own network
interfaces (ENIs) in the VPC's private subnets: through them, CloudFront reaches the internal NLB on its private
address.

```mermaid
flowchart LR
    U((browser)) -->|"HTTPS, the app's domain"| CF["CloudFront<br/>(AWS edge, outside the VPC)"]
    CF -->|"/assets, index.html"| S3["S3 bucket<br/>(private, origin access control)"]
    subgraph VPC["the VPC"]
        ENI["VPC origin<br/>CloudFront's ENIs<br/>in the private subnets"] --> NLB["internal NLB"]
        NLB --> ENVOY["Envoy proxy pods"] -->|HTTPRoute| POD["app pods"]
    end
    CF -->|"/api/*"| ENI
```

| Compared with a public load balancer | Why it matters                                                                                                                                          |
| ------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------- |
| it cannot be bypassed                | every request passes CloudFront: its headers, its cache, a WAF if one is added                                                                          |
| no public address on the cluster     | no public IPv4 to pay for, a smaller attack surface                                                                                                     |
| one domain for the page and the API  | the Content-Security-Policy can say `'self'`, and there is no CORS to configure                                                                         |
| the price                            | a VPC origin takes about 10 minutes to make and to delete; while its ENIs exist, the VPC cannot be deleted, so `teardown.sh` removes the app root first |

The VPC still has its **internet gateway**, but not for this traffic: it serves the NAT gateway, the way out (images,
Cognito, Bedrock). Requests to the app come in through the VPC origin, not through the internet gateway.

## The code

### Envoy Gateway and our objects

`terraform/platform/gateway.tf`

```hcl
resource "helm_release" "envoy_gateway" {
  name             = "envoy-gateway"
  repository       = "oci://docker.io/envoyproxy"
  chart            = "gateway-helm"
  version          = var.envoy_gateway_chart_version      # WITH the v: v1.10.1
  namespace        = "envoy-gateway-system"
  create_namespace = true
  depends_on       = [module.lb_controller]               # it must exist to create, and later delete, the NLB
}

resource "helm_release" "platform_gateway" {
  name             = "platform-gateway"
  chart            = "${path.module}/charts/platform-gateway"
  namespace        = "gateway"
  create_namespace = true
  values = [yamlencode({
    gatewayName = var.gateway.name                         # "public"
    scheme      = var.gateway.scheme                       # internet-facing | internal
    allowedRoutesLabel = { key = "gateway-access", value = "true" }
  })]
  depends_on = [helm_release.envoy_gateway]                # the CRDs come with it
}
```

- **Envoy Gateway has no IAM role.** It never calls AWS: it creates a `LoadBalancer` Service for its proxy, and the LB
  Controller turns that Service into an NLB. "Not every controller needs an IAM role" (md 13.5).
- **`depends_on = [module.lb_controller]`** works both ways: on create the LB Controller is there to build the NLB; on
  destroy Envoy Gateway goes first, so the LB Controller can still delete it. Otherwise the NLB is orphaned and billed.
- **A local chart** again, for the CRD objects (the reason: guide 07).
- **Chart versions differ in format:** this chart's version has a `v`, the LB Controller's and Karpenter's do not. A
  wrong `v` is a "chart not found" at apply time.

`terraform/platform/charts/platform-gateway/templates/envoyproxy.yaml`

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata:
  name: nlb
  namespace: {{ .Release.Namespace }}
spec:
  provider:
    type: Kubernetes
    kubernetes:
      envoyDeployment:
        replicas: 2
      envoyService:
        annotations:
          service.beta.kubernetes.io/aws-load-balancer-type: external          # the LB Controller handles it
          service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: ip     # straight to the pod IPs
          service.beta.kubernetes.io/aws-load-balancer-scheme: {{ required "scheme is required" .Values.scheme | quote }}
```

`terraform/platform/charts/platform-gateway/templates/gateway.yaml`

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: {{ required "gatewayName is required" .Values.gatewayName }}
  namespace: {{ .Release.Namespace }}
spec:
  gatewayClassName: envoy
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      allowedRoutes:
        namespaces:
          from: Selector                # not "All"
          selector:
            matchLabels:
              {{ .Values.allowedRoutesLabel.key }}: {{ .Values.allowedRoutesLabel.value | quote }}
```

- **The annotations are the contract** between two controllers: Envoy Gateway puts them on its Service, the LB
  Controller reads them. `type: external` = "the LB Controller, not the old built-in cloud provider";
  `target-type: ip` = the NLB sends traffic to the **pod IPs** directly (every pod has a VPC IP, guide 02);
  `internet-facing` = into the public subnets tagged `kubernetes.io/role/elb`. Phase 1 and phase 5 meet here.
- **`allowedRoutes: from: Selector`:** a random namespace cannot attach a route to the public entry point and hijack a
  path. **This is a permission that lives in a Gateway API object, not in RBAC** (md 13.6): the namespace needs the
  label `gateway-access=true`. With GitOps, Argo CD sets it on the namespaces it creates (guide 10).
- **HTTP only** in the template; HTTPS (a certificate for the project's domain) belongs to the project.
- The **proxy runs in `envoy-gateway-system`**, not in `gateway`: only the `Gateway` object is there (a correction
  after live test 1).

### The default StorageClass

`terraform/platform/storage.tf`

```hcl
resource "kubernetes_storage_class_v1" "gp3" {
  metadata {
    name = "gp3"
    annotations = {
      "storageclass.kubernetes.io/is-default-class" = "true"     # exactly one default per cluster
    }
  }
  storage_provisioner    = "ebs.csi.aws.com"                     # the EBS CSI driver (guide 04)
  parameters = {
    type      = "gp3"
    encrypted = "true"                                           # parameters are always strings
  }
  volume_binding_mode    = "WaitForFirstConsumer"
  reclaim_policy         = "Delete"
  allow_volume_expansion = true
}
```

- **Live test 1, problem 2:** this file was planned and documented but **empty**. Older EKS marked `gp2` as the default,
  so nobody noticed; the newer one does not, and every PVC without a `storageClassName` stayed `Pending` ("no storage
  class is set"). Only a run found it: documentation can claim what the code does not do.
- **`WaitForFirstConsumer`:** an EBS volume lives in **one** AZ. It is created only when the pod is scheduled, in that
  pod's AZ; `Immediate` could put it in an AZ where the pod can never run.
- **`Delete`:** deleting the PVC deletes the volume (no forgotten, billed volumes). For a production database,
  `Retain` protects the data from an accidental PVC delete.
- **`kubernetes_storage_class_v1`:** the kubernetes provider 3.x uses the `_v1` names everywhere.

### metrics-server

It is an EKS addon in the infra root, after the node group (guide 04), always on, no toggle:

| Decision          | Why                                                                       |
| ----------------- | ------------------------------------------------------------------------- |
| always on         | without it an HPA would silently never scale, and it is one small pod     |
| an EKS addon      | versioned with the other addons; no extra Helm release to keep up to date |
| no IAM            | it reads the kubelets, never AWS                                          |
| not for Karpenter | Karpenter works from pod **requests**, not from measured usage            |

## Permissions in this part

| Identity / mechanism           | Kind                  | Gives                                                             |
| ------------------------------ | --------------------- | ----------------------------------------------------------------- |
| Envoy Gateway's ServiceAccount | RBAC (from the chart) | read Gateway API objects, manage its proxy Deployment and Service |
| the `allowedRoutes` selector   | Gateway API           | which namespaces may attach HTTPRoutes                            |
| the LB Controller (guide 06)   | Pod Identity          | the NLB itself                                                    |
| the EBS CSI driver (guide 04)  | Pod Identity          | the volumes behind the gp3 StorageClass                           |
| metrics-server                 | RBAC (from the addon) | read the kubelets' metrics                                        |

A developer team with `edit` rights in its namespace (guide 03) may write HTTPRoutes there; it may not touch the
Gateway in `gateway`. For finer rules ("HTTPRoutes yes, Gateways never") md 13.6 shows the RBAC.

## Check it

```bash
kubectl -n gateway get gateway public                                     # PROGRAMMED True, an ADDRESS
kubectl get deploy,svc -A -l gateway.envoyproxy.io/owning-gateway-name=public
kubectl get storageclass                                                  # gp3 (default)
kubectl top nodes                                                         # values from metrics-server

# the whole path, with temporary namespaces
./scripts/smoke-test.sh --skip-karpenter                                  # tests 1, 2, 3, 6
```

## When it fails

| Symptom                                                 | Meaning                                                                                    |
| ------------------------------------------------------- | ------------------------------------------------------------------------------------------ |
| the Gateway has no address                              | the LB Controller did not build the NLB: its logs (guide 06)                               |
| an HTTPRoute exists but gets no traffic                 | `kubectl describe httproute` → `Accepted=False`: the namespace lacks `gateway-access=true` |
| a PVC `Pending`, "no storage class is set"              | no default StorageClass                                                                    |
| a PVC `Pending`, the CSI controller logs `AccessDenied` | the EBS CSI driver's role (guide 04)                                                       |
| `kubectl top`: "Metrics API not available"              | `kubectl get apiservice v1beta1.metrics.k8s.io` → not `Available`                          |

## More

- `docs/notes.md`: "Phase 5" (Gateway API, default gp3 StorageClass), "Live test 1" (problem 2), "The order of the next phases, and metrics-server".
- `docs/eks-jogosultsagok.md`: 9.6 (addons, StorageClass), 11.1, 13.5 (Gateway API), 13.6 (roles with RBAC), 17.2.
- Guide 13: the HPA that reads metrics-server, with a working example in `k8s/examples/scaling/`.
- **In the projects** (what the four applications did with it, what their live tests found):
  [the way in](../the-projects-as-examples.md#the-way-in-guides-02-06-08).
