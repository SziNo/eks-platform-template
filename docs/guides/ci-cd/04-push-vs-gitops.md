# CI/CD 04. Deploying an application: GitHub Actions (push) or Argo CD (GitOps, pull)

## The problem

The image is built and in ECR (guide `03-worked-example.md`). How does the new version get **into the cluster**? Two
models are common:

- **Push:** the CI pipeline itself deploys: a GitHub Actions job runs `helm upgrade` or `kubectl apply` against the
  cluster. This is what most projects start with.
- **Pull (GitOps):** the CI only changes git; a controller **inside** the cluster (Argo CD) sees the change and applies
  it. This is what the template offers with `enable_gitops = true` (guide `infrastructure/10-gitops-argocd.md`).

Both work. They differ in **who holds cluster credentials**, **what the source of truth is**, and **what happens when
someone changes the cluster by hand**.

## The pieces

|                            | Push (GitHub Actions deploys)                                | Pull (Argo CD deploys)                                 |
| -------------------------- | ------------------------------------------------------------ | ------------------------------------------------------ |
| who applies to the cluster | a CI job on a GitHub runner                                  | Argo CD, inside the cluster                            |
| identity in AWS            | an OIDC role **with an EKS access entry**                    | none for deploying (the CI only pushes images)         |
| identity in Kubernetes     | the CI role: `AmazonEKSEditPolicy` on a namespace (or admin) | Argo CD's ServiceAccount, limited by an **AppProject** |
| network                    | the runner must reach the EKS API endpoint                   | Argo CD reaches git (outbound); nothing reaches in     |
| source of truth            | the last successful pipeline run                             | the git repository                                     |
| a manual `kubectl edit`    | stays until the next deploy                                  | changed back (`selfHeal`)                              |
| rollback                   | re-run an old pipeline / `helm rollback`                     | `git revert`                                           |

## The picture

### Push

```mermaid
flowchart LR
    DEV["git push"] --> CI["GitHub Actions<br/>test · build · push image"]
    CI --> DEP["deploy job<br/>OIDC → role with access entry<br/>helm upgrade / kubectl apply"]
    DEP -- "Kubernetes API<br/>(the endpoint must be reachable)" --> K8S["cluster"]
```

### Pull (GitOps)

```mermaid
flowchart LR
    DEV["git push"] --> CI["GitHub Actions<br/>test · build · push image"]
    CI -- "PR: image tag = SHA<br/>in k8s/apps/backend/" --> GIT["git repository"]
    ARGO["Argo CD (inside the cluster)"] -- "pull every few minutes" --> GIT
    ARGO -- "apply · prune · self-heal" --> K8S["cluster"]
```

The arrow into the cluster changes direction: in the push model something **outside** reaches **in**; in the pull
model something **inside** reaches **out**.

## The code

### Push: a deploy job in GitHub Actions

What a push deploy needs, on top of the image workflow:

`.github/workflows/backend-deploy.yml` (an example, not in the template)

```yaml
name: backend-deploy
on:
  workflow_run:
    workflows: [backend-image]        # after the image was pushed
    types: [completed]
    branches: [main]
permissions: {}
concurrency:
  group: deploy-backend
  cancel-in-progress: false
jobs:
  deploy:
    if: github.event.workflow_run.conclusion == 'success'
    runs-on: ubuntu-24.04
    environment: production           # an approval before every deploy (optional)
    permissions:
      contents: read
      id-token: write
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - uses: aws-actions/configure-aws-credentials@dc15517bef6b1d2dbba9c6871a971c61ecfbc08e # v6.3.2
        with:
          role-to-assume: ${{ secrets.AWS_ROLE_DEPLOY_ARN }}
          aws-region: ${{ vars.AWS_REGION }}
      - name: Deploy
        env:
          CLUSTER: ${{ vars.CLUSTER_NAME }}
          REGION: ${{ vars.AWS_REGION }}
          SHA: ${{ github.event.workflow_run.head_sha }}
        run: |
          aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION"
          helm upgrade --install backend ./charts/backend -n backend \
            --set image.tag="$SHA" --wait --timeout 5m
```

And on the AWS side, the deploy role needs a way **into** the cluster:

`terraform/infra/access.tf` (an example, not in the template)

```hcl
resource "aws_eks_access_entry" "ci_deploy" {
  cluster_name  = module.eks.cluster_name
  principal_arn = module.github_oidc.role_arns["deploy"]
  type          = "STANDARD"
}

resource "aws_eks_access_policy_association" "ci_deploy" {
  cluster_name  = module.eks.cluster_name
  principal_arn = aws_eks_access_entry.ci_deploy.principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSEditPolicy"
  access_scope {
    type       = "namespace"
    namespaces = ["backend"]            # only the app's namespace
  }
}
```

**What this means in this template:** the EKS endpoint accepts only your IP (`public_access_cidrs`). A GitHub-hosted
runner has a random IP, so this job could not reach the cluster. The push model would need one of the options the
notes rejected for the platform root: open the endpoint, add the runner's IP per job, or a self-hosted runner inside
the VPC (not for a public repository). This is one reason the template offers GitOps instead.

### Pull: what the CI does instead

The CI builds and pushes the image (`03-worked-example.md`), then opens a PR that changes **one line** in git:

`k8s/apps/backend/deployment.yaml`

```yaml
spec:
  template:
    spec:
      containers:
        - name: backend
          image: 123456789012.dkr.ecr.eu-west-1.amazonaws.com/my-project/backend:3f2a9c…   # the new SHA
```

After the merge, Argo CD sees the commit and syncs. The CI job never touches the cluster: it needs **no** access
entry, **no** kubeconfig, **no** route to the endpoint.

## Step by step: the same change in both models

**A new version of `backend`:**

| Step       | Push                                     | Pull                                             |
| ---------- | ---------------------------------------- | ------------------------------------------------ |
| 1          | commit to `apps/backend/`, PR, merge     | the same                                         |
| 2          | CI: test, build, push `backend:<sha>`    | the same                                         |
| 3          | CI: `helm upgrade --set image.tag=<sha>` | CI: a PR with the new tag in `k8s/apps/backend/` |
| 4          | –                                        | merge (by you, or auto-merge after the checks)   |
| 5          | the pods roll                            | Argo CD syncs within minutes, the pods roll      |
| afterwards | the cluster = the last run               | the cluster = git                                |

**Someone runs `kubectl scale deployment backend --replicas=5` by hand:**

| Push                                                                                                                      | Pull                                                                                            |
| ------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| 5 replicas until the next deploy, which may or may not reset it (Helm resets only what it manages); nobody sees the drift | Argo CD marks it `OutOfSync` and sets it back to what git says within seconds (with `selfHeal`) |

**The new version is broken:**

| Push                                                                               | Pull                                                                               |
| ---------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------- |
| `helm rollback backend` (by hand, with cluster access), or re-run the old pipeline | `git revert` of the tag commit; Argo CD rolls back; the history shows who did what |

**The CI is compromised** (a leaked token, a malicious action):

| Push                                                                        | Pull                                                                                                          |
| --------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------- |
| the attacker has the deploy role: cluster access to the namespace (or more) | the attacker can push images and open PRs, but cannot touch the cluster; a merge still needs the branch rules |

## Advantages and disadvantages

### Push (GitHub Actions deploys)

| Advantages                                                                       | Disadvantages                                                                                           |
| -------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------- |
| simple: one tool, everything in the pipeline                                     | the CI holds **cluster credentials** (a bigger target)                                                  |
| immediate feedback: the job fails if the rollout fails (`--wait`)                | the CI must **reach** the API endpoint (open endpoint, runner IPs, or a self-hosted runner)             |
| no extra component in the cluster                                                | **drift:** hand-made changes stay unnoticed                                                             |
| familiar, many examples                                                          | the cluster's state = "whatever the last run did"; rebuilding a cluster means re-running every pipeline |
| works the same for things outside Kubernetes (a database migration, a CDN purge) | rollback needs cluster access or an old pipeline run                                                    |

### Pull (Argo CD)

| Advantages                                                            | Disadvantages                                                                                        |
| --------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------- |
| **no cluster credentials in CI**; nothing reaches into the cluster    | one more component to run, upgrade and secure (5 pods)                                               |
| **git is the truth:** a new cluster syncs to the same state by itself | feedback is indirect: the CI is green, the sync can still fail (watch Argo CD, or add notifications) |
| **drift is corrected** (`selfHeal`) and visible (`OutOfSync`)         | a manual hotfix is overwritten: change git, not the cluster                                          |
| **audit and rollback** are git history and `git revert`               | git write access = deploy access: branch protection matters even more                                |
| an AppProject limits what each app may deploy                         | more moving parts: the image tag bump needs its own automation (a PR, or Image Updater)              |
| scales to many clusters (one repo, many Argo CD instances)            | secrets need a GitOps-friendly answer (External Secrets, Sealed Secrets), never plain in git         |

## Permissions in this part

|                            | Push                                                         | Pull                                                                           |
| -------------------------- | ------------------------------------------------------------ | ------------------------------------------------------------------------------ |
| AWS: the CI                | OIDC role: ECR push **+ `eks:DescribeCluster`** (kubeconfig) | OIDC role: ECR push only                                                       |
| Kubernetes: the CI         | **access entry** + `AmazonEKSEditPolicy` on the namespace    | none                                                                           |
| Kubernetes: in the cluster | –                                                            | Argo CD's ServiceAccount (wide RBAC) + the **AppProject** (what an app may do) |
| GitHub                     | the deploy environment's reviewers                           | branch protection on the followed branch = who may deploy                      |
| network                    | the runner → the EKS endpoint                                | Argo CD → GitHub (outbound)                                                    |

The key difference in one sentence: **in the push model, the pipeline's identity is a cluster user; in the pull
model, the pipeline's identity only writes to git, and the cluster trusts git** (md 20.1, delegated permissions).

## Which one, when

| Situation                                                     | Choose                                                                        |
| ------------------------------------------------------------- | ----------------------------------------------------------------------------- |
| a first project, one cluster, a public endpoint is acceptable | push is simpler to start with                                                 |
| a private or IP-restricted endpoint (like this template)      | pull: nothing needs to reach in                                               |
| several clusters or environments with the same apps           | pull: each cluster syncs from git                                             |
| compliance: who changed what, when, reviewed by whom          | pull: every change is a reviewed commit                                       |
| steps outside Kubernetes (migrations, cache purges)           | push, or pull + a job/hook (Argo CD sync hooks, a CI job before the tag bump) |
| a team that is not yet comfortable with git workflows         | push, until it is                                                             |

**A common hybrid:** the CI does everything except the deploy (test, build, push, scan, then a PR with the new tag),
and Argo CD does the deploy. That is the shape this template prepares for.

## Check it

```bash
# pull model: what Argo CD thinks
kubectl -n argocd get applications                       # SYNC STATUS, HEALTH STATUS
kubectl -n argocd describe application backend           # why OutOfSync / Degraded

# drift test (pull): change something by hand, watch it come back
kubectl -n backend scale deployment backend --replicas=5 && sleep 20 && kubectl -n backend get deployment backend

# push model: what Helm thinks
helm -n backend history backend
helm -n backend rollback backend <revision>
```

## When it fails

| Symptom                                            | Model | Meaning                                                                            |
| -------------------------------------------------- | ----- | ---------------------------------------------------------------------------------- |
| the deploy job: `dial tcp …: i/o timeout`          | push  | the runner cannot reach the endpoint (`public_access_cidrs`)                       |
| the deploy job: `Unauthorized`                     | push  | the CI role has no access entry                                                    |
| the deploy job: `forbidden … in the namespace "x"` | push  | the access policy's namespace scope is wrong                                       |
| CI green, the app still old                        | pull  | the tag PR is not merged, or the sync failed: `kubectl -n argocd get applications` |
| a hotfix done with `kubectl` disappeared           | pull  | `selfHeal`, working as designed: put the fix into git                              |
| `OutOfSync` forever on `replicas`                  | pull  | an HPA scales it: leave `replicas` out of git                                      |

## More

- `01-how-to-think.md` ("From infrastructure to an application"), `03-worked-example.md` (the tag-bump PR job).
- `infrastructure/10-gitops-argocd.md`: Argo CD in this template.
- `docs/eks-jogosultsagok.md`: 7 (access entries for a deploy role), 10.2 and 11.3 (what to give a CI), 20 (delegated permissions).
- **In the projects** (what the four applications did with it, what their live tests found):
  [deploying](../the-projects-as-examples.md#deploying-ci-cd-04-05-guide-10).
