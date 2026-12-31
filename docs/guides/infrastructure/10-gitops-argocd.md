# 10. GitOps with Argo CD

> Live-tested in live test 2 (2026-12-17), with two fixes: the AppProject must allow `Namespace` objects (closed by a
> ValidatingAdmissionPolicy), and Argo CD 3 renamed the deletion finalizer. Both below.

## The problem

Without GitOps, whoever deploys an application needs **cluster access**: you with `kubectl`, or a CI job with an
access entry. Every deploy is an action nobody can see afterwards, and a hand-made change silently stays.

With GitOps **the git repository is the source of truth**. Argo CD runs inside the cluster, watches a folder of the
repo, and makes the cluster look like it. Two consequences:

- **the CI needs no cluster rights** (pull, not push): it only writes to git;
- **every change is a commit:** visible, reviewable, reverted with `git revert`.

The platform itself stays in Terraform; Argo CD deploys only the **project's applications**. Optional:
`enable_gitops = true`.

## The pieces

| Piece                              | Where                                                              | Role                                                                        |
| ---------------------------------- | ------------------------------------------------------------------ | --------------------------------------------------------------------------- |
| the switch and the settings        | `terraform/platform/variables.tf`                                  | `enable_gitops` (needs Karpenter), `gitops { chart, repo, revision, path }` |
| namespace `argocd`, Argo CD (Helm) | `terraform/platform/modules/gitops/main.tf`, `values/argo-cd.yaml` | 5 pods on Karpenter nodes                                                   |
| AppProject + ApplicationSet        | `terraform/platform/modules/gitops/apps.tf`, `charts/gitops-apps/` | what an app may do; one Application per folder                              |
| the apps                           | `k8s/apps/<app>/` (+ `k8s/apps/README.md`: the rules)              | plain manifests, one folder per app                                         |
| the outputs                        | `terraform/platform/outputs.tf`                                    | the password command, the port-forward command                              |
| teardown, smoke test 8             | `scripts/`                                                         | applications deleted first; Argo CD and the repo checked                    |

## The picture

```mermaid
flowchart LR
    DEV["you / the app's CI"] -- "git push" --> GIT["GitHub repo<br/>k8s/apps/backend/<br/>k8s/apps/frontend/"]
    subgraph CL["cluster"]
        AS["ApplicationSet project-apps<br/>(git directory generator)"]
        A1["Application backend<br/>project: project (fixed)"]
        A2["Application frontend"]
        CTRL["Argo CD application-controller"]
        NS1["namespace backend<br/>gateway-access=true"]
        NS2["namespace frontend"]
    end
    AS -- "reads the folders" --> GIT
    AS --> A1 & A2
    CTRL -- "pull every few minutes" --> GIT
    CTRL -- "apply, prune, self-heal" --> NS1 & NS2
```

## The code

### The switch

`terraform/platform/variables.tf`

```hcl
variable "enable_gitops" {
  type = bool
  validation {
    condition     = !var.enable_gitops || var.enable_karpenter
    error_message = "enable_gitops needs enable_karpenter = true: the system nodes have no room for the Argo CD pods (t3.medium: at most 17 pods per node)."
  }
}

variable "gitops" {
  type = object({
    argo_cd_chart_version = string
    repo_url              = string      # YOUR repo, public
    revision              = string      # the branch (or tag, or commit) Argo CD follows
    path                  = string      # k8s/apps
  })
  validation {
    condition     = startswith(var.gitops.repo_url, "https://")
    error_message = "gitops.repo_url must be an https:// URL of a PUBLIC repo (a private repo needs credentials: not in the template yet)."
  }
  validation {
    condition     = !startswith(var.gitops.path, "/") && !endswith(var.gitops.path, "/")
    error_message = "gitops.path is relative to the repo root, without a leading or trailing slash, e.g. k8s/apps."
  }
}
```

- **`https://` only:** a `git@github.com:…` URL would need an SSH key. The validation enforces the "public repo, no
  credentials" decision, with a message that says why.
- **`revision`, not `branch`:** Argo CD's own word; a tag pins a release exactly.

`terraform/platform/main.tf`

```hcl
module "gitops" {
  source     = "./modules/gitops"
  count      = var.enable_gitops ? 1 : 0
  settings   = var.gitops
  depends_on = [module.karpenter]        # Argo CD runs on Karpenter nodes
}
```

### Argo CD itself

`terraform/platform/modules/gitops/main.tf`

```hcl
resource "kubernetes_namespace_v1" "this" {
  metadata {
    name = "argocd"                     # no gateway-access label: the UI is not published
  }
}

resource "helm_release" "argo_cd" {
  name       = "argo-cd"
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argo-cd"
  version    = var.settings.argo_cd_chart_version
  namespace  = kubernetes_namespace_v1.this.metadata[0].name
  values     = [file("${path.module}/values/argo-cd.yaml")]
  timeout    = 900
}
```

`terraform/platform/modules/gitops/values/argo-cd.yaml`

```yaml
global:
  nodeSelector:
    node-role: apps                     # every Argo CD pod on Karpenter nodes

dex:
  enabled: false                        # SSO: not needed behind a port-forward
notifications:
  enabled: false                        # Slack / e-mail on sync events: later

configs:
  params:
    server.insecure: true               # plain HTTP INSIDE the cluster; the port-forward is the API server's TLS

controller:
  resources: { requests: { cpu: 100m, memory: 256Mi } }
# ... small requests for server, repoServer, applicationSet, redis
```

- **Five pods:** the application-controller (a StatefulSet: it syncs), the server (UI and API), the repo-server (clones
  git, renders manifests), redis (cache), the applicationset-controller (makes Applications from a generator).
- **`global.nodeSelector`** reaches every component at once.
- **`server.insecure`** does not weaken the cluster: the Service is `ClusterIP`, and a port-forward is tunnelled
  through the API server's TLS. Without it the server redirects to HTTPS with a self-signed certificate.
- **The admin password is generated by Argo CD** at its first start (`argocd-initial-admin-secret`), so it is not in
  the Terraform state. The output is the **command** that reads it, not the password (and therefore not sensitive).

### The rules and the generator: a local chart

`terraform/platform/modules/gitops/apps.tf`

```hcl
locals {
  # teardown.sh KEEP_NAMESPACES + argocd: no application may deploy into them
  platform_namespaces = ["default", "kube-system", "kube-public", "kube-node-lease", "gateway",
                         "envoy-gateway-system", "monitoring", local.namespace]
  # + the project's own, from tfvars (gitops.extra_denied_namespaces, e.g. ["external-secrets"])
  denied_namespaces = distinct(concat(local.platform_namespaces, var.settings.extra_denied_namespaces))
}

resource "helm_release" "apps" {
  name      = "gitops-apps"
  chart     = local.apps_chart_dir                    # local chart: the CRDs come with the Argo CD release
  namespace = kubernetes_namespace_v1.this.metadata[0].name
  values = [yamlencode({
    chartHash        = local.apps_chart_hash          # SHA-1 of the chart files: an edit triggers an upgrade (guide 07)
    repoURL          = var.settings.repo_url
    revision         = var.settings.revision
    path             = var.settings.path
    deniedNamespaces = local.denied_namespaces
  })]
  depends_on = [helm_release.argo_cd]
}
```

`charts/gitops-apps/templates/appproject.yaml`

```yaml
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: project
  namespace: {{ .Release.Namespace }}
spec:
  sourceRepos:
    - {{ required "repoURL is required" .Values.repoURL | quote }}       # only the project's repo
  destinations:
    - server: https://kubernetes.default.svc
      namespace: "*"                                                   # any namespace...
    {{- range required "deniedNamespaces is required" .Values.deniedNamespaces }}
    - server: https://kubernetes.default.svc
      namespace: {{ printf "!%s" . | quote }}                          # ...EXCEPT the platform's ("!" = deny, it always wins)
    {{- end }}
  clusterResourceWhitelist:                                            # of the cluster-wide objects ONLY Namespace
    - group: ""
      kind: Namespace
```

`charts/gitops-apps/templates/applicationset.yaml`

```yaml
apiVersion: argoproj.io/v1alpha1
kind: ApplicationSet
metadata:
  name: project-apps
  namespace: {{ .Release.Namespace }}
spec:
  goTemplate: true
  goTemplateOptions: ["missingkey=error"]
  generators:
    - git:
        repoURL: {{ required "repoURL is required" .Values.repoURL | quote }}
        revision: {{ required "revision is required" .Values.revision | quote }}
        directories:
          - path: {{ printf "%s/*" (required "path is required" .Values.path) | quote }}
  template:
    metadata:
      name: '{{`{{ .path.basename }}`}}'
      finalizers:
        - resources-finalizer.argocd.argoproj.io # deleting the Application deletes what it deployed (Argo CD 3 name)
    spec:
      project: project                           # fixed HERE, not in git
      source:
        repoURL: {{ .Values.repoURL | quote }}
        targetRevision: {{ .Values.revision | quote }}
        path: '{{`{{ .path.path }}`}}'
      destination:
        server: https://kubernetes.default.svc
        namespace: '{{`{{ .path.basename }}`}}'  # the folder name is the namespace
      syncPolicy:
        automated:
          prune: true                            # removed from git → removed from the cluster
          selfHeal: true                         # changed by hand → changed back
        retry:                                   # a failed sync again: 10 s, 20 s, 40 s ... then every 3 min
          limit: -1                              # no count limit (the ArgoCdApp* alerts say when it is stuck)
          backoff: { duration: 10s, factor: 2, maxDuration: 3m }
        syncOptions:
          - CreateNamespace=true
        managedNamespaceMetadata:
          labels:
            gateway-access: "true"               # the permission to attach a route; an HTTPRoute makes it public
            pod-security.kubernetes.io/enforce: restricted # no root, no privilege escalation, a seccomp profile
            pod-security.kubernetes.io/warn: restricted
```

- **Two template languages in one file:** Helm and the ApplicationSet both use `{{ }}`. ``{{`{{ .path.basename }}`}}``
  is a Helm **raw string**: Helm prints `{{ .path.basename }}` unchanged, and the ApplicationSet controller fills it
  in, once per folder.
- **The git directory generator:** every folder under `k8s/apps/` becomes one Application, named after the folder,
  deployed into a namespace of the same name. A new app is a new folder; a deleted folder deletes the app (the
  finalizer removes its objects; the namespace stays, empty).
- **`retry`, without a count limit:** automated sync does not try a failed sync of the same commit again by itself,
  and Argo CD's default retry (5 tries in a few minutes) is short for a fresh lab. An app's first sync can wait on
  something Terraform is still building: in the second project the ExternalSecret of the database failed until RDS
  was ready (about 10 minutes). A limit of 10 tries (about 20 minutes) came next, and the third project's first sync
  passed at the 9th: a secret got its value late, and External Secrets waits longer after every failure. So no count
  limit, at most 3 minutes between two tries, and `apply-all.sh` force-syncs the ExternalSecrets after the app root.
- **A stuck app is not quiet:** with `enable_observability = true` Argo CD's application controller exposes its
  metrics (a ServiceMonitor), and two alerts watch `argocd_app_info`: `ArgoCdAppNotSynced` and `ArgoCdAppUnhealthy`,
  after 30 minutes. They live in Argo CD's own chart values (`modules/gitops/main.tf`), added only with
  observability: without it the ServiceMonitor and PrometheusRule CRDs do not exist.
- **`restricted` on every project namespace:** the labels come from here, not from git, so an app folder cannot lower
  them. A pod that asks for root, privilege escalation or capabilities is refused when it is created. The platform's
  own namespaces are Terraform's, with their own levels.
- **The denied namespaces:** the platform's own, plus `gitops.extra_denied_namespaces` for the namespaces a project
  adds outside Argo CD (the second project installed the External Secrets operator with its own Terraform: an app
  folder called `external-secrets` would have deployed into the operator's namespace).
- **`selfHeal`:** a `kubectl scale --replicas=3` on a Deployment that git describes with 1 replica is changed back
  within seconds. Consequence: for a Deployment scaled by an HPA, leave `replicas` out of git.
- **Images by tag, never `latest`:** with `latest` git does not change on a new image, so Argo CD sees nothing, and
  there is no rollback. The project's CI writes the commit SHA into the manifest: a new version is a new commit.

### Why an ApplicationSet, not "app of apps"

In the common "app of apps" pattern, a root Application reads **Application YAMLs** from git. Every Application YAML
has a `spec.project` field, chosen by **whoever writes the YAML**. With `project: default` every limit is bypassed:
the `default` project, which Argo CD creates by itself, may deploy anything anywhere, `kube-system` included.

|                         | App of apps                       | ApplicationSet (this template)      |
| ----------------------- | --------------------------------- | ----------------------------------- |
| in git                  | Application YAMLs                 | plain manifests, one folder per app |
| who picks the `project` | the author of the YAML (a bypass) | the platform, fixed in the template |
| the namespace           | in the YAML                       | the folder name                     |

**The rule behind it:** if a permission decision is in the hands of the party it should limit, it is not a limit.

### Namespaces: allowed, and guarded

Argo CD creates the namespace itself (`CreateNamespace`), with the label set by the platform. The first design kept
`clusterResourceWhitelist: []`, assuming that this creation is outside the project check. Live test 2: it is not, every
app failed with `resource :Namespace is not permitted in project project`. So the AppProject allows `Namespace`.

That opens a gap: the `!` deny list protects only **namespaced** objects, and for cluster-wide ones Argo CD checks
only the KIND. A `monitoring` Namespace manifest in an app folder could take over the real `monitoring`, and when it
is later removed from git, `prune` would **delete** it. The gap is closed in another layer, the API server:

`charts/gitops-apps/templates/namespace-guard.yaml`

```yaml
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: gitops-platform-namespaces
spec:
  failurePolicy: Fail                    # cannot be evaluated → refused
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE", "DELETE"]
        resources: ["namespaces"]
  matchConditions:                       # only Argo CD's ServiceAccounts: Terraform and you are not affected
    - name: argo-cd-only
      expression: 'request.userInfo.username.startsWith("system:serviceaccount:{{ .Release.Namespace }}:")'
  validations:                           # the AppProject's deny list
    - expression: '!(request.name in {{ required "deniedNamespaces is required" .Values.deniedNamespaces | toJson }})'
      messageExpression: '"namespace " + request.name + " belongs to the platform: Argo CD may not create, change or delete it"'
      reason: Forbidden
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: gitops-platform-namespaces
spec:
  policyName: gitops-platform-namespaces
  validationActions: [Deny]
```

- **ValidatingAdmissionPolicy:** a rule in CEL that the API server itself checks (GA since Kubernetes 1.30): no extra
  controller like Kyverno or Gatekeeper. Neither a bug in Argo CD nor a manifest in git can get around it.
- **Defense in depth:** the AppProject is Argo CD's own rule, the policy is Kubernetes'. If one fails, the other holds.
- **Test it without changing anything:** `--dry-run=server` runs the whole admission chain, `--as` asks as another
  identity (see "Check it").

### The teardown order

`scripts/teardown.sh` (step 2, before the project namespaces)

```bash
if kubectl get crd applicationsets.argoproj.io > /dev/null 2>&1; then
  info "Argo CD: deleting the ApplicationSets and Applications (and what they deployed)"
  kubectl delete applicationsets.argoproj.io --all --all-namespaces --wait=false
  kubectl delete applications.argoproj.io --all --all-namespaces --wait=false
  # normally gone in seconds; one that stays (a finalizer Argo CD ignores) loses its finalizers after 3 minutes
  if ! kubectl wait applications.argoproj.io --all --all-namespaces --for=delete --timeout=3m > /dev/null 2>&1; then
    # ... warn + kubectl patch ... '{"metadata":{"finalizers":null}}' for each one left
  fi
fi
```

- If the namespaces went first, `selfHeal` would recreate them at once.
- The Applications' finalizer can only be removed by a **running** Argo CD. After the platform destroy nobody could,
  and the `argocd` namespace would hang in `Terminating`.
- `argocd` is in `KEEP_NAMESPACES`: Terraform deletes it in step 5, in the right order.
- **The finalizer's name changed in Argo CD 3:** `resources-finalizer.argocd.argoproj.io`. The old
  `resources-finalizer.argoproj.io` (still in most guides) is ignored silently: the Application stays "Deleting"
  forever, with no error and no event (live test 2). The names a running version knows:

```bash
kubectl -n argocd exec argo-cd-argocd-application-controller-0 -- sh -c \
  "grep -aoE 'resources-finalizer[a-z0-9./-]*' \$(command -v argocd-application-controller) | sort -u"
```

- **A wait needs a way out:** the teardown waits 3 minutes, then removes the finalizers that are left (with a
  warning); the namespaces are deleted right after, with what the applications deployed.

### Testing a change from a branch

Argo CD follows `gitops.revision` (normally `main`). To try a GitOps change on a test cluster: push a branch,
`revision = "<branch>"` in the platform tfvars, plan + apply (1 change), test, back to `main`, apply. The revision is
the same for every application: never on a shared cluster. Steps: `k8s/apps/README.md`.

## Permissions in this part

**Delegated permissions** (md 20): a program with wide rights works on behalf of whoever can write to git.

| Layer                          | Who decides                     | What it allows                                                                 |
| ------------------------------ | ------------------------------- | ------------------------------------------------------------------------------ |
| Kubernetes RBAC                | the Argo CD chart's ClusterRole | the application-controller: practically everything, everywhere                 |
| **AppProject** (Argo CD's own) | the platform (Terraform)        | an Application: this repo, these namespaces, of cluster-wide only Namespace    |
| **ValidatingAdmissionPolicy**  | the platform (Terraform)        | Argo CD's ServiceAccounts: never create, change or delete a platform namespace |
| GitHub                         | branch protection, reviews      | who can write to `k8s/apps/` on the followed branch = who can deploy           |
| AWS                            | –                               | **none**: Argo CD reads a public repo; images are pulled by the node role      |

- **Write access to git is now cluster access** (for the project's namespaces): the followed branch must be protected.
- **The CI loses its cluster rights:** it pushes images and commits; Argo CD pulls.
- **The AppProject is enforced by Argo CD, not by Kubernetes:** whoever bypasses Argo CD (its ServiceAccount, the
  `argocd` namespace) bypasses the AppProject. Nobody else gets access to that namespace, and the platform
  namespaces are guarded by the API server too (the ValidatingAdmissionPolicy).
- **Inside its own namespace an app is free** to create Roles and RoleBindings: the namespace is the boundary.

## Check it

```bash
kubectl -n argocd get pods -o wide                                         # 5 Running, on node-role=apps nodes
kubectl -n argocd get appproject project -o yaml | grep -A12 destinations  # the deny list
kubectl -n argocd get applicationset project-apps -o jsonpath='{.status.conditions}' | jq   # ErrorOccurred False
kubectl -n argocd get applications                                         # one per folder of k8s/apps/
kubectl get validatingadmissionpolicy gitops-platform-namespaces            # the guard
./scripts/smoke-test.sh --skip-karpenter                                   # test 8

# the guard, without changing anything: Forbidden for Argo CD, allowed for you
kubectl label ns monitoring x=1 --dry-run=server --as=system:serviceaccount:argocd:argocd-application-controller
kubectl label ns monitoring x=1 --dry-run=server

# the UI
eval "$(terraform -chdir=terraform/platform output -raw argocd_admin_password_command)"   # user: admin
kubectl -n argocd port-forward svc/argo-cd-argocd-server 8080:80                          # http://localhost:8080
```

## When it fails

| Symptom                                                        | Meaning                                                                    |
| -------------------------------------------------------------- | -------------------------------------------------------------------------- |
| ApplicationSet `ErrorOccurred True`, "authentication required" | the repo is private (or the URL is wrong)                                  |
| an Application `OutOfSync`, "namespace X is not permitted"     | the folder is named like a platform namespace                              |
| "resource :Namespace is not permitted in project"              | the AppProject's whitelist has no `Namespace`: `CreateNamespace` needs it  |
| "ValidatingAdmissionPolicy … belongs to the platform"          | a `Namespace` manifest of a platform namespace in the folder: remove it    |
| an Application stays "Deleting", no error, no event            | the pre-Argo-CD-3 finalizer name: `resources-finalizer.argocd.argoproj.io` |
| still `OutOfSync` after fixing the AppProject                  | a failed auto-sync of the same commit is not retried: Sync in the UI       |
| `kubectl get applications -w` shows nothing for minutes        | the generator reads git every 3 minutes; `-w` prints no header until then  |
| a hand-made change disappears                                  | `selfHeal`, working as designed: change git instead                        |
| an HPA and Argo CD fight over `replicas`                       | `replicas` in git: leave it out for HPA-scaled Deployments                 |
| `argocd` hangs in `Terminating` after a teardown               | Applications with finalizers left, Argo CD already gone: delete them first |

## More

- `docs/notes.md`: "Phase 9: GitOps".
- `k8s/apps/README.md`: the rules for an app folder.
- `docs/eks-jogosultsagok.md`: 20 (delegated permissions, AppProject, ApplicationSet vs app of apps, finalizers), 10.2 and 11.3 (the CI without cluster access).
- **In the projects** (what the four applications did with it, what their live tests found):
  [the order of a deploy: sync waves](../the-projects-as-examples.md#the-order-of-a-deploy-migrations-and-sync-waves-guide-10).
