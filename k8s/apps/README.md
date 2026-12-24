# k8s/apps: the project's applications, deployed by Argo CD

Used only if `enable_gitops = true` (`terraform/platform/terraform.tfvars`). Argo CD watches this folder
(`gitops.path`) on the branch `gitops.revision`, and keeps the cluster the same as git.

## One folder = one application = one namespace

```text
k8s/apps/
├── backend/          -> Argo CD Application "backend", namespace "backend"
│   ├── deployment.yaml
│   ├── service.yaml
│   └── httproute.yaml
└── frontend/         -> Application "frontend", namespace "frontend"
    └── ...
```

- A new folder is deployed within a few minutes after the commit (the ApplicationSet reads the repo every 3 minutes);
  a deleted folder is removed with everything in it (the namespace stays, empty). Both checked in live test 2.
- Plain Kubernetes manifests (or a `kustomization.yaml`), no Argo CD objects: the platform's ApplicationSet makes the
  Application, in the AppProject `project` (`terraform/platform/modules/gitops/charts/gitops-apps`).
- A change by hand (`kubectl edit`, `kubectl scale`) is changed back: git is the source of truth.
- A failed sync is tried again for about 20 minutes (the ApplicationSet's `retry`): an app whose first sync waits on
  something Terraform is still building (a database, a secret) heals by itself. After that only a new commit or a
  sync by hand helps (the UI's Sync button).
- CI checks every folder here (and `k8s/jobs/*`) with `kubectl kustomize` + kubeconform (`terraform-pr.yml`,
  `helm-charts` job).

## The rules (the AppProject enforces them)

| Rule                                                                                           | Why                                                        |
| ---------------------------------------------------------------------------------------------- | ---------------------------------------------------------- |
| No `namespace:` in the manifests (or the folder's name)                                        | the namespace is the folder's name; Argo CD creates it     |
| No cluster-wide objects (`ClusterRole`, CRDs, ...) and no `Namespace` manifests                | they belong to the platform; Argo CD creates the namespace |
| Folder names: not a platform namespace (`kube-system`, `gateway`, `monitoring`, `argocd`, ...) | the AppProject denies them                                 |
| Folder names: not the project's own namespaces either (`gitops.extra_denied_namespaces`)       | e.g. `external-secrets`: the operator's namespace          |
| Pods that run as non-root, with no privilege escalation, no capabilities and a seccomp profile | the namespace enforces `restricted`; git cannot lower it   |
| A Deployment scaled by an HPA: leave `replicas` out                                            | otherwise Argo CD and the HPA overwrite each other         |
| Images (ECR or GHCR) with a fixed tag (the commit SHA), not `latest`                           | a new image = a new tag in git = a new commit Argo CD sees |
| A dashboard: a ConfigMap labelled `grafana_dashboard: "1"` in the app's folder                 | Grafana's sidecar loads it from every namespace            |

## Public traffic

The namespace gets `gateway-access: "true"`, so an HTTPRoute in the folder may attach to the public Gateway:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: { name: backend }
spec:
  parentRefs: [{ name: public, namespace: gateway }]
  hostnames: ["api.example.com"]
  rules:
    - backendRefs: [{ name: backend, port: 80 }]
```

Without an HTTPRoute nothing is public.

A `Namespace` manifest of a platform namespace (`monitoring`, `argocd`, ...) is refused twice: the AppProject denies
the destination, and the API server refuses any change of a platform namespace by Argo CD (`namespace-guard.yaml`, a
ValidatingAdmissionPolicy).

## Testing a change from a branch

Normally `gitops.revision = "main"` and stays so: what is merged is what runs. To try a GitOps change on a TEST
cluster before it goes into `main`:

1. Commit it on a branch and push it (Argo CD reads GitHub, not your machine): `git push -u origin my-branch`.
2. `terraform/platform/terraform.tfvars`: `revision = "my-branch"` in the `gitops` object, then
   `terraform -chdir=terraform/platform plan -out=tfplan` (1 change: `gitops-apps`) and `apply tfplan`.
3. Test it (the ApplicationSet reads the branch within 3 minutes).
4. Back: `revision = "main"`, plan + apply again; then a pull request, or delete the branch.

The revision is the same for EVERY application: never point a shared cluster at a branch, and never forget step 4.

## Status

```bash
kubectl -n argocd get applications              # SYNC STATUS: Synced, HEALTH STATUS: Healthy
kubectl -n argocd port-forward svc/argo-cd-argocd-server 8080:80   # the UI: http://localhost:8080
```
