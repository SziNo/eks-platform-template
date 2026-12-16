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

- A new folder is deployed within a few minutes after the commit; a deleted folder is removed with everything in it
  (the namespace stays, empty).
- Plain Kubernetes manifests (or a `kustomization.yaml`), no Argo CD objects: the platform's ApplicationSet makes the
  Application, in the AppProject `project` (`terraform/platform/modules/gitops/charts/gitops-apps`).
- A change by hand (`kubectl edit`, `kubectl scale`) is changed back: git is the source of truth.

## The rules (the AppProject enforces them)

| Rule                                                                                           | Why                                                            |
| ---------------------------------------------------------------------------------------------- | -------------------------------------------------------------- |
| No `namespace:` in the manifests (or the folder's name)                                        | the namespace is the folder's name; Argo CD creates it         |
| No cluster-wide objects (`Namespace`, `ClusterRole`, CRDs, ...)                                | a sync with one fails: they belong to the platform (Terraform) |
| Folder names: not a platform namespace (`kube-system`, `gateway`, `monitoring`, `argocd`, ...) | the AppProject denies them                                     |
| A Deployment scaled by an HPA: leave `replicas` out                                            | otherwise Argo CD and the HPA overwrite each other             |
| Images from ECR with a fixed tag (the commit SHA), not `latest`                                | a new image = a new tag in git = a new commit Argo CD sees     |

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

## Status

```bash
kubectl -n argocd get applications              # SYNC STATUS: Synced, HEALTH STATUS: Healthy
kubectl -n argocd port-forward svc/argo-cd-argocd-server 8080:80   # the UI: http://localhost:8080
```
