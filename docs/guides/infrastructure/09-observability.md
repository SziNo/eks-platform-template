# 09. Observability: Prometheus, Grafana, Loki, Alloy

> Live-tested in live test 2 (2026-12-17): 27 Prometheus targets, the `kube-system` logs in Loki, Grafana with the
> generated password, the teardown without a hanging namespace or volume. One fix: the node agents' priority (Alloy).

## The problem

Without observability, a cluster is a black box: you learn that something is wrong when a user tells you. Two kinds
of signal are needed: **metrics** (numbers over time: CPU, memory, restarts, request rates) and **logs** (what the
pods printed). Both must be collected from every node, stored for a while, and shown in one place. The template does
it with an optional stack, switched on by `enable_observability = true`.

## The pieces

| Piece                                        | Where (`terraform/platform/modules/observability/`)      | Role                                                                            |
| -------------------------------------------- | -------------------------------------------------------- | ------------------------------------------------------------------------------- |
| namespace `monitoring`, the Grafana password | `main.tf`                                                | a generated password in the Secret `grafana-admin`                              |
| kube-prometheus-stack                        | `prometheus.tf`, `values/kube-prometheus-stack.yaml`     | Prometheus + operator, Alertmanager, Grafana, node-exporter, kube-state-metrics |
| Loki (SingleBinary)                          | `loki.tf`, `values/loki.yaml`                            | the log store, one pod, a gp3 volume                                            |
| Alloy (DaemonSet)                            | `alloy.tf`, `values/alloy.yaml`, `config/pod-logs.alloy` | collects every pod's logs, sends them to Loki                                   |
| the switch, the settings                     | `terraform/platform/variables.tf`, `main.tf`             | `enable_observability` (needs Karpenter), `observability { … }`                 |
| the outputs                                  | `terraform/platform/outputs.tf`                          | the Grafana password (sensitive), the port-forward command                      |
| smoke test 7, teardown                       | `scripts/`                                               | checks it works; waits for its volumes at teardown                              |

## The picture

```mermaid
flowchart LR
    subgraph NODES["every node"]
        NE["node-exporter<br/>(DaemonSet)"]
        AL["Alloy<br/>(DaemonSet)"]
        KL["kubelet / cAdvisor"]
    end
    subgraph MON["namespace monitoring (on Karpenter nodes)"]
        KSM["kube-state-metrics"]
        PROM["Prometheus<br/>gp3 10Gi, 2 days"]
        LOKI["Loki<br/>gp3 10Gi, 2 days"]
        GRAF["Grafana"]
        AM["Alertmanager"]
    end
    API["Kubernetes API"]
    NE -- scrape --> PROM
    KL -- scrape --> PROM
    KSM -- scrape --> PROM
    PROM --> AM
    API -- "pods/log" --> AL --> LOKI
    PROM --> GRAF
    LOKI --> GRAF
    YOU((you)) -- "kubectl port-forward" --> GRAF
```

## The code

### The switch and its settings

`terraform/platform/variables.tf`

```hcl
variable "enable_observability" {
  type = bool
  validation {
    condition     = !var.enable_observability || var.enable_karpenter
    error_message = "enable_observability needs enable_karpenter = true: the system nodes have no room for about 10 more pods (t3.medium: at most 17 pods per node)."
  }
}

variable "observability" {
  type = object({
    kube_prometheus_stack_chart_version = string
    loki_chart_version                  = string
    alloy_chart_version                 = string
    retention_days                      = number
    prometheus_volume_gi                = number
    loki_volume_gi                      = number
  })
}
```

`terraform/platform/main.tf`

```hcl
module "observability" {
  source     = "./modules/observability"
  count      = var.enable_observability ? 1 : 0
  settings   = var.observability
  depends_on = [module.karpenter, kubernetes_storage_class_v1.gp3]
}
```

- **The validation reads another variable** (`!a || b` = "if a then b"): the plan stops with a clear message before
  anything is created.
- **`depends_on`:** the stack runs on Karpenter nodes and stores its data on gp3 volumes; it refers to neither, so the
  order must be said. On destroy it reverses: the stack (and its volumes) go while the EBS CSI driver still runs.
- **The settings object always has a value**, even when the switch is off: switching on is one line in tfvars.

### The namespace and the Grafana password

`main.tf`

```hcl
resource "kubernetes_namespace_v1" "this" {
  metadata {
    name = "monitoring"            # no gateway-access label: nothing here is published
  }
}

resource "random_password" "grafana_admin" {
  length  = 24
  special = false                  # letters and digits: no quoting trouble in a shell
}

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
```

`terraform/platform/outputs.tf`

```hcl
output "grafana_admin_password" {
  value     = var.enable_observability ? module.observability[0].grafana_admin_password : null
  sensitive = true
}
```

- **Never the chart's default password** (`prom-operator`: it is in every tutorial).
- **`sensitive = true` is required:** an output of a sensitive value must be sensitive too, or Terraform stops
  ("Output refers to sensitive values"). It protects against printing a secret by accident. Read it with
  `terraform output -raw grafana_admin_password`.
- The password is in the **Terraform state** (that is why the state bucket is the most protected thing, guide 01).

### Prometheus, Grafana, Alertmanager: kube-prometheus-stack

`prometheus.tf`

```hcl
resource "helm_release" "kube_prometheus_stack" {
  name       = "kube-prometheus-stack"
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "kube-prometheus-stack"
  version    = var.settings.kube_prometheus_stack_chart_version
  namespace  = kubernetes_namespace_v1.this.metadata[0].name
  values     = [file("${path.module}/values/kube-prometheus-stack.yaml")]
  set = [
    { name = "prometheus.prometheusSpec.retention",     value = "${var.settings.retention_days}d" },
    { name = "prometheus.prometheusSpec.retentionSize", value = "${floor(var.settings.prometheus_volume_gi * 0.85)}GB" },
    { name = "prometheus.prometheusSpec.storageSpec.volumeClaimTemplate.spec.resources.requests.storage",
      value = "${var.settings.prometheus_volume_gi}Gi" },
  ]
  timeout    = 900                                       # a Karpenter node may have to start first
  depends_on = [kubernetes_secret_v1.grafana_admin]      # Grafana reads it at its first start
}
```

`values/kube-prometheus-stack.yaml` (the important parts)

```yaml
# EKS runs the control plane: these cannot be scraped; without this their targets are "down" forever
kubeControllerManager: { enabled: false }
kubeScheduler: { enabled: false }
kubeEtcd: { enabled: false }
kubeProxy: { enabled: false }
defaultRules:
  rules: { etcd: false, kubeControllerManager: false, kubeSchedulerAlerting: false, kubeSchedulerRecording: false, kubeProxy: false }

prometheus:
  prometheusSpec:
    nodeSelector: { node-role: apps }                     # Karpenter nodes: the system nodes are full
    serviceMonitorSelectorNilUsesHelmValues: false        # pick up EVERY ServiceMonitor, a project's too
    podMonitorSelectorNilUsesHelmValues: false
    ruleSelectorNilUsesHelmValues: false
    storageSpec:
      volumeClaimTemplate:
        spec: { storageClassName: gp3, accessModes: ["ReadWriteOnce"] }

grafana:
  nodeSelector: { node-role: apps }
  admin:
    existingSecret: grafana-admin                         # main.tf
    userKey: admin-user
    passwordKey: admin-password
  persistence: { enabled: false }                         # dashboards and data sources come from code
  sidecar:
    dashboards: { searchNamespace: ALL }                  # dashboard ConfigMaps from every namespace (below)
  additionalDataSources:
    - name: Loki
      type: loki
      url: http://loki.monitoring.svc.cluster.local:3100

prometheus-node-exporter: {}                              # a DaemonSet: no nodeSelector, EVERY node
```

- **Dashboards from every namespace:** Grafana's sidecar loads each ConfigMap labelled `grafana_dashboard: "1"`. By
  default only from `monitoring`; with `ALL` a project ships its dashboard next to its app, in git, and Argo CD
  deploys it (Argo CD may not write into `monitoring`, a platform namespace). It reveals nothing new: every
  dashboard reads the same data sources, which already see the whole cluster.
- **One chart for the whole metrics side:** the operator (it runs Prometheus from a `Prometheus` object), Prometheus,
  Alertmanager, Grafana, node-exporter (node metrics), kube-state-metrics (object states: replicas, restarts), and
  ready-made dashboards and alert rules.
- **Static values in a file, dynamic ones with `set`:** the YAML file is testable with `helm template`; the retention
  and the volume size come from tfvars. `retentionSize` (85 % of the volume) keeps a full disk from stopping Prometheus.
- **`…NilUsesHelmValues: false`:** by default Prometheus only watches the ServiceMonitors of its own release. With
  `false`, a project's ServiceMonitor is scraped without a special label.
- **Everything on `node-role: apps`** (Karpenter nodes) except the DaemonSets, which must run on every node.

### Loki: the log store

`values/loki.yaml` (the important parts)

```yaml
deploymentMode: SingleBinary          # one pod, not the 3+ components of SimpleScalable
loki:
  auth_enabled: false                 # one tenant
  commonConfig: { replication_factor: 1 }
  storage: { type: filesystem }       # its own gp3 volume, not S3 (S3 would need a Pod Identity role)
  compactor:
    retention_enabled: true           # without it the retention would delete nothing
    delete_request_store: filesystem
singleBinary:
  replicas: 1
  nodeSelector: { node-role: apps }
  persistence: { enabled: true, storageClass: gp3 }
backend: { replicas: 0 }
read: { replicas: 0 }
write: { replicas: 0 }
gateway: { enabled: false }           # Grafana talks to Loki directly
chunksCache: { enabled: false }       # the memcached caches ask for GiBs of memory
resultsCache: { enabled: false }
```

`loki.tf` sets `loki.limits_config.retention_period` to `retention_days * 24` hours and the volume size.

### Alloy: the log collector

`alloy.tf`

```hcl
resource "helm_release" "alloy" {
  # ...
  values = [
    file("${path.module}/values/alloy.yaml"),
    yamlencode({ alloy = { configMap = { content = file("${path.module}/config/pod-logs.alloy") } } }),
  ]
  depends_on = [helm_release.loki]
}
```

`values/alloy.yaml`

```yaml
controller:
  type: daemonset          # one pod on EVERY node
  priorityClassName: system-node-critical   # a full node makes room for it (an app pod is evicted, Karpenter reschedules it)
alloy:
  configMap: { create: true }
  mounts:
    varlog: false          # no host directory: the logs come through the Kubernetes API
```

`config/pod-logs.alloy`

```alloy
// 1. The pods of THIS node (HOSTNAME = the node's name, set by the chart from spec.nodeName)
discovery.kubernetes "pods" {
  role = "pod"
  selectors {
    role  = "pod"
    field = "spec.nodeName=" + coalesce(sys.env("HOSTNAME"), constants.hostname)
  }
}

// 2. Few labels with few values: Loki indexes only the labels
discovery.relabel "pods" {
  targets = discovery.kubernetes.pods.targets
  rule {
    source_labels = ["__meta_kubernetes_namespace"]
    target_label  = "namespace"
  }
  // ... pod, container, app
}

// 3. Read the logs through the Kubernetes API, like kubectl logs
loki.source.kubernetes "pods" {
  targets    = discovery.relabel.pods.output
  forward_to = [loki.write.default.receiver]
}

// 4. Send them to Loki
loki.write "default" {
  endpoint {
    url = "http://loki.monitoring.svc.cluster.local:3100/loki/api/v1/push"
  }
}
```

- **A pipeline of components:** each block's output is the next one's input (`discovery.kubernetes.pods.targets` →
  `discovery.relabel` → `loki.source.kubernetes` → `loki.write`).
- **The configuration as a value:** a multi-line file does not fit into a `set`, so `alloy.tf` passes it with
  `yamlencode`.
- **Why through the API and not from `/var/log/pods`:** most guides mount the node's log directory (hostPath).
  Bottlerocket's **SELinux** keeps containers out of the host's files, even as root, unless privileged (md 19.2). The
  API needs only an RBAC right (`pods/log`), and the right is visible in a ClusterRole.
- **Low-cardinality labels:** every distinct label value is a new index stream in Loki; Kubernetes labels like a pod
  template hash would make it slow and big.
- **Alloy, not Promtail:** Promtail is deprecated, Alloy replaces it.
- **`system-node-critical`** (also for node-exporter, in `kube-prometheus-stack.yaml`): a node agent must run on EVERY
  node. Live test 2: Alloy stayed `Pending` ("Too many pods") on a small node launched before the DaemonSet existed.

### How you reach it

No HTTPRoute, no load balancer, no public URL:

```bash
terraform -chdir=terraform/platform output -raw grafana_admin_password      # user: admin (no newline after it!)
terraform -chdir=terraform/platform output -raw grafana_admin_password | clip.exe   # WSL: straight to the clipboard
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80
# http://localhost:3000; Dashboards (the list: http://localhost:3000/dashboards); Explore → Loki for the logs
```

A port-forward goes through the Kubernetes API with **your** credentials: whoever reaches Grafana already has cluster
access. A Grafana login on the internet would need TLS, a domain, rate limits.

## Permissions in this part

**No AWS identity at all:** everything is stored locally on gp3 volumes (the EBS CSI driver's role creates them,
guide 04). The permissions are all on the Kubernetes side, and one level below it.

| Who                  | Kubernetes rights (the charts' ClusterRoles)                       | Why                                           |
| -------------------- | ------------------------------------------------------------------ | --------------------------------------------- |
| Prometheus           | list / watch pods, services, endpoints, nodes; read `/metrics`     | service discovery: who to scrape              |
| Prometheus operator  | its own CRDs, StatefulSets, Secrets, ConfigMaps                    | it runs Prometheus from a `Prometheus` object |
| kube-state-metrics   | **list** almost every kind, **Secrets too**                        | metrics from object states                    |
| Alloy                | list pods, **`pods/log` get**                                      | the logs through the API                      |
| Grafana's sidecar    | ConfigMaps (and Secrets) by label                                  | dashboards from ConfigMaps                    |
| Loki, node-exporter  | none                                                               | –                                             |
| you, port-forwarding | `pods/portforward` create; `services/proxy` get for the smoke test | a subresource right, not just `pods`          |

- **Read-wide, write-nothing** is the right shape for monitoring. The risk is `list secrets`: a list returns the
  **content**. kube-state-metrics exports only metadata, but its ServiceAccount could read every Secret; its `secrets`
  collector can be switched off in a stricter cluster (md 19.1).
- **SELinux is the third gate** (md 19.2): IAM (AWS), RBAC (Kubernetes), and the node's operating system.

## Check it

```bash
kubectl -n monitoring get pods -o wide                                     # all Running, on node-role=apps nodes
kubectl -n monitoring get pvc                                              # two gp3 volumes, Bound
./scripts/smoke-test.sh --skip-karpenter                                   # test 7: targets up, Loki logs, Grafana healthy

# the same checks by hand, through the API server (no port-forward)
kubectl get --raw /api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:9090/proxy/api/v1/targets | grep -o '"health":"up"' | wc -l
kubectl get --raw /api/v1/namespaces/monitoring/services/loki:3100/proxy/loki/api/v1/label/namespace/values
kubectl auth can-i list secrets -A --as=system:serviceaccount:monitoring:kube-prometheus-stack-kube-state-metrics
```

## When it fails

| Symptom                                                                       | Meaning                                                                                      |
| ----------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------- |
| plan: "enable_observability needs enable_karpenter = true"                    | working as designed                                                                          |
| pods `Pending` for minutes                                                    | a Karpenter node is starting (the 900 s timeout covers it), or the NodePool limit is reached |
| Prometheus targets of the control plane "down"                                | the EKS control plane parts were not switched off in the values                              |
| no logs in Loki                                                               | `kubectl -n monitoring logs ds/alloy`: RBAC (`pods/log`) or the Loki URL                     |
| Alloy `permission denied` on `/var/log/pods`                                  | a hostPath configuration on Bottlerocket: read through the API                               |
| one Alloy pod `Pending`, "Too many pods"                                      | a full (small) node: `priorityClassName: system-node-critical`, no small Karpenter sizes     |
| the Grafana password is refused                                               | copied with the prompt: `output -raw` prints no newline (use `\| clip.exe` on WSL)           |
| EBS CSI logs: "could not find the requested resource (get volumesnapshot...)" | the `snapshot-controller` addon is not installed: noise, PVCs work                           |
| the `monitoring` namespace hangs at destroy                                   | a finalizer of the operator's objects: the operator was removed first (the teardown order)   |

### Alert rules: cause each one once

A rule can be valid PromQL and still watch nothing. In the third project the rule "most requests are refused with
401" never fired, even with only bad tokens coming in: Spring Security refuses a bad token in a filter, before a route
is chosen, so the request metric records it with `uri="UNKNOWN"`, and the rule counted only `uri=~"/api.*"`. Rules on
web frameworks' request metrics: a request refused before routing (401, 403, 404 for an unknown path) carries a
placeholder route (`UNKNOWN`, `root`, `unmatched`), not the path. The test of a rule is to cause its problem on a live
cluster and watch it go Pending, then Firing (Grafana: Alerting → Alert rules, the "Data source managed" part).

## More

- `docs/notes.md`: "Phase 8: observability".
- `docs/eks-jogosultsagok.md`: 19 (observability permissions: who reads what, SELinux, port-forward and proxy subresources).
- **In the projects** (what the four applications did with it, what their live tests found):
  [observability and alerts](../the-projects-as-examples.md#observability-and-alerts-guide-09).
