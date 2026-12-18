# 12. Helm, Kustomize, and why Terraform installs the charts

## The problem

Everything in Kubernetes is an object described in YAML: a Deployment, a Service, a ServiceAccount, a ClusterRole,
a CRD. One component is many of them: the AWS Load Balancer Controller is about 20 objects, kube-prometheus-stack
well over 100. Writing them by hand raises four questions:

1. **Parameters:** the same component needs other values in every cluster (cluster name, region, an IAM role).
2. **Versions:** the authors release new versions; upgrading 100 objects by hand is error-prone.
3. **Removal:** which objects belong to the component, so that all of them (and only they) go away?
4. **Order:** some things must exist before others (an IAM role before the pod, a CRD before the object that uses it).

Two tools answer the first three in different ways (**Helm** and **Kustomize**); **Terraform** answers the fourth
for the platform, and ties everything to the AWS side.

## Helm: a package manager for Kubernetes

| Word           | Meaning                                                                                                                                                                  |
| -------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **chart**      | a package: `Chart.yaml` (name, version), `values.yaml` (the default settings), `templates/` (YAML with placeholders)                                                     |
| **values**     | the settings you give: they fill the placeholders (`{{ .Values.clusterName }}`)                                                                                          |
| **release**    | one installed copy of a chart, with a name, in a namespace                                                                                                               |
| **repository** | where charts are downloaded from: an HTTP index (`https://aws.github.io/eks-charts`) or an OCI registry (`oci://public.ecr.aws/karpenter`), stored like container images |
| **revision**   | every install or upgrade of a release is a numbered revision: `helm history`, `helm rollback`                                                                            |

```text
chart (templates + default values)  +  your values  ──helm──►  YAML objects  ──►  Kubernetes API
                                                                    │
                          release "aws-load-balancer-controller", revision 3 (a Secret in its namespace)
```

- **A template language, not plain YAML:** `{{ if }}`, `{{ range }}`, functions (`toYaml`, `required`). Powerful,
  but a mistake shows up only when it is rendered: always check with `helm template` before installing.
- **Helm remembers the release** in a Secret (`sh.helm.release.v1.<name>.v<revision>`) in the release's namespace:
  that is how `upgrade` knows what to change and `uninstall` knows what to delete.
- **Somebody else's software:** the authors of a component (AWS, Grafana, the Prometheus community) publish a chart;
  you set values. You do not maintain their 100 objects, only your few settings.

```bash
helm repo add eks https://aws.github.io/eks-charts            # an HTTP repository
helm show values eks/aws-load-balancer-controller --version 3.7.1 | less   # every setting, with comments
helm template t eks/aws-load-balancer-controller --version 3.7.1 -f my-values.yaml | less   # render, install nothing
helm list -A                                                    # the releases of the cluster
helm history aws-load-balancer-controller -n kube-system        # its revisions
```

**Two traps worth knowing:**

- **CRDs:** a chart's `crds/` folder is installed on the FIRST install only, never upgraded or deleted by Helm (on
  purpose: deleting a CRD deletes every object of that kind). Charts that need CRD upgrades put them in templates
  (Karpenter, Envoy Gateway) or ship a separate CRD chart.
- **Drift:** `kubectl edit` on an object of a release is not seen by Helm; the next upgrade may overwrite it, or not
  (three-way merge). Change a release only through its values.

## Kustomize: patching plain YAML

Kustomize has **no template language**. You write ordinary, valid YAML (the **base**) and a `kustomization.yaml`
that lists the files and the changes to make on them.

```text
k8s/apps/helpdesk/
├── kustomization.yaml     the list: which files, which changes
├── deployment.yaml        ordinary YAML, valid on its own
├── service.yaml
└── httproute.yaml
```

```yaml
# kustomization.yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: helpdesk                 # set on every object
resources:
  - deployment.yaml
  - service.yaml
  - httproute.yaml
images:
  - name: backend                   # the image name used in deployment.yaml ...
    newName: 123456789012.dkr.ecr.eu-west-1.amazonaws.com/helpdesk/backend
    newTag: 3f2c1ab                  # ... replaced by this; CI sets it: kustomize edit set image backend=...:<sha>
configMapGenerator:
  - name: backend-config            # a ConfigMap with a hash suffix in its name: a new value -> a new name ->
    literals: [DJANGO_DEBUG=false]  # the Deployment changes -> pods restart with the new value
```

```bash
kubectl kustomize k8s/apps/helpdesk     # render (Kustomize is built into kubectl)
kubectl apply -k k8s/apps/helpdesk      # render + apply
```

- **Built into `kubectl`** (`-k`): no extra tool, no install.
- **Overlays:** one base and small differences per environment (`overlays/staging`, `overlays/prod`), each a
  `kustomization.yaml` that points to the base and patches it. No `if`s: what is different is a patch.
- **No release:** Kustomize renders and stops. Who applied what, and what to delete, is somebody else's job: `kubectl`
  with a label (`--prune -l app=helpdesk`), or Argo CD (which tracks every object it applied).

## Helm or Kustomize?

| Question                                  | Helm                                             | Kustomize                                             |
| ----------------------------------------- | ------------------------------------------------ | ----------------------------------------------------- |
| Whose software?                           | **somebody else's** component with many settings | **your own** application's manifests                  |
| How are the variations expressed?         | values in templates (`if`, loops)                | patches on plain YAML                                 |
| Does it remember what it installed?       | yes, the release (upgrade, rollback, uninstall)  | no: `kubectl` or Argo CD does                         |
| What do you read when something is wrong? | the rendered output (`helm template`)            | the files themselves (and `kubectl kustomize`)        |
| Typical use                               | install the LB Controller, Karpenter, Prometheus | the app's Deployment, Service, route, per environment |

They are not rivals: a common setup installs the platform with Helm charts and keeps the applications in Kustomize;
Argo CD understands both (and Kustomize can even render a Helm chart, `helmCharts:`).

**In these repositories:** the platform's components are Helm charts (their authors publish them); a project's own
application is Kustomize (`helpdesk-cloud-native`: `k8s/apps/helpdesk/`), plain YAML that is easy to read and review.

## Why Terraform installs the charts (and not `helm install` in a script)

Every Helm release of the platform is a `helm_release` resource of the `helm` Terraform provider:

| Release                            | Where                           | Chart from                            |
| ---------------------------------- | ------------------------------- | ------------------------------------- |
| AWS Load Balancer Controller       | `modules/lb-controller/main.tf` | HTTP repository (AWS)                 |
| Karpenter                          | `modules/karpenter/helm.tf`     | OCI (`public.ecr.aws`)                |
| Karpenter's NodePool + NodeClass   | `modules/karpenter/helm.tf`     | **local** (`charts/karpenter-nodes`)  |
| Envoy Gateway                      | `gateway.tf`                    | OCI (Docker Hub)                      |
| The Gateway, EnvoyProxy            | `gateway.tf`                    | **local** (`charts/platform-gateway`) |
| kube-prometheus-stack, Loki, Alloy | `modules/observability/`        | HTTP repositories                     |
| Argo CD                            | `modules/gitops/main.tf`        | HTTP repository                       |
| The AppProject, ApplicationSet     | `modules/gitops/apps.tf`        | **local** (`charts/gitops-apps`)      |

`terraform/platform/modules/lb-controller/main.tf`

```hcl
resource "helm_release" "this" {
  name       = "aws-load-balancer-controller"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = var.chart_version            # pinned: the same chart every time, upgrades are a tfvars change
  namespace  = local.namespace

  values = [yamlencode({                    # HCL -> YAML: Terraform values go in directly
    clusterName = var.cluster_name           # from the infra root
    region      = var.region
    vpcId       = var.vpc_id
    # ...
  })]

  depends_on = [module.role]                # the Pod Identity role BEFORE the pods start
}
```

**What Terraform adds on top of Helm:**

1. **One run, the right order, both directions.** The IAM role and its Pod Identity association are AWS resources;
   the chart is a Kubernetes release. `depends_on` creates the role first (a pod gets its credentials when it starts,
   md 9.7), and `destroy` goes in reverse: the LB Controller is removed only after Envoy Gateway, so it can still
   delete the NLB it created.
2. **Values from the AWS side, never copied by hand:** the cluster name, the VPC, the role ARN, the interruption
   queue of Karpenter come straight from other resources or the infra root.
3. **One state, one plan:** `terraform plan` shows a chart upgrade next to an IAM change; drift on the release (its
   values, version, status) is visible in the same place.
4. **Toggles:** `count = var.enable_observability ? 1 : 0` switches a whole stack (charts, namespace, roles) on and off.

**Alternatives that were not chosen:**

- **`helm install` in `apply-all.sh`:** no state, no dependency graph, no plan; the order and the values would be
  scripted by hand, and the teardown would have to undo them in the right order too.
- **Argo CD for the platform itself:** Argo CD runs IN the cluster, which must exist first, with its networking and
  roles: a chicken-and-egg problem. The common split, used here: **Terraform for the platform, GitOps or CI for the
  applications** (guide 10, ci-cd 04).

### Local charts: for our own objects of a CRD

Some objects are ours, not a vendor's: Karpenter's NodePool, the Gateway, the AppProject. They are objects of a CRD
that only exists after another release is installed. Terraform's `kubernetes_manifest` checks the CRD already at plan
time, so on an empty cluster it fails. A small **local chart** (`chart = "${path.module}/charts/..."`) is not checked
at plan time, takes its values from Terraform, and is tested with `helm template` (the `helm-charts` CI job).

`terraform/platform/modules/karpenter/helm.tf`

```hcl
locals {
  nodes_chart_dir  = "${path.module}/charts/karpenter-nodes"
  # the SHA-1 of every file of the chart
  nodes_chart_hash = sha1(join("", [for f in fileset(local.nodes_chart_dir, "**") : filesha1("${local.nodes_chart_dir}/${f}")]))
}

resource "helm_release" "nodes" {
  chart  = local.nodes_chart_dir
  values = [yamlencode({
    chartHash = local.nodes_chart_hash   # unused by the templates: only to make an edit visible
    # ...
  })]
}
```

**Why `chartHash`** (live test 2, notes "Problem 3"): the helm provider notices a change of a local chart only
through a new `version` in its `Chart.yaml`. An edited template planned "no changes". The hash of the files in the
values makes every edit a change of the values, so the plan shows an upgrade. All three local charts have it.

## Kustomize and Terraform?

It can be done, but it is rarely the right place:

| Way                                                            | What it is                                                                  |
| -------------------------------------------------------------- | --------------------------------------------------------------------------- |
| the `kustomization` provider (community, `kbst/kustomization`) | renders a Kustomize folder and applies every object as a Terraform resource |
| `kubectl_manifest` + a rendered file                           | another community provider, object by object                                |
| a local Helm chart                                             | what this repository does for its own objects (above)                       |

The reason it is rare is not the tool but **the life cycle**: the platform changes a few times a month and needs
AWS resources around it; an application changes with every commit. Putting the application into Terraform would
mean a plan and an apply (with admin rights on the cluster and AWS) for every image tag, and the image tag would
live in the Terraform state. So:

- **Platform:** Terraform + Helm (this repository).
- **Applications:** Kustomize, applied by **CI** with rights for one namespace only (push, `helpdesk-cloud-native`)
  or by **Argo CD** (pull, guide 10, the next project).

## Check yourself

1. What does Helm store in the cluster, and what would `helm uninstall` not know without it?
2. Why is a CRD in a chart's `crds/` folder not upgraded by `helm upgrade`?
3. `kubectl apply -k` deploys the app; a file is deleted from the folder. Is the object deleted from the cluster? What
   does Argo CD do differently?
4. Why must the Pod Identity association exist BEFORE the LB Controller's pods start, and how does Terraform make sure?
5. Why are the NodePool, the Gateway and the AppProject in local charts, and not `kubernetes_manifest` resources?
6. You change a template of `charts/platform-gateway`; what makes `terraform plan` show the change?
7. Why does the helpdesk app use Kustomize and not a Helm chart of its own, and why is it not installed by Terraform?

<details><summary>Answers</summary>

1. The release: a Secret per revision with the rendered objects and the values. Without it Helm would not know which
   objects belong to the release (what to upgrade, what to delete).
2. On purpose: an upgraded or deleted CRD can break or delete every object of its kind in the whole cluster. Charts
   that need it put the CRDs in templates or a separate chart.
3. No: plain `kubectl apply` only creates and updates; deleting needs `--prune` with a label selector. Argo CD
   remembers every object it applied (tracking) and deletes what left git (`prune: true`).
4. A pod gets its AWS credentials when it is created (md 9.7): without the association it starts without them and
   keeps failing. `depends_on = [module.role]` creates the role and the association first.
5. They are objects of CRDs that are installed by another release in the same apply; `kubernetes_manifest` checks the
   CRD at plan time and fails on an empty cluster. A local chart is not checked at plan time.
6. `chartHash`: the SHA-1 of the chart's files is in the release's values, so any edit changes the values.
7. It is our own app with one environment: plain YAML with a few patches (the image tag) is simpler to read and review
   than templates. It changes with every commit, so CI deploys it with rights for one namespace; Terraform stays for
   the slow-changing platform and AWS parts.

</details>
