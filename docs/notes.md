# Learning notes

Theory and structure behind this project: the _why_, not the _how to run it_ (that is in the README).
References like "md 7.3" point to chapters of my EKS permissions study guide.

---

## Phase 0: Repository and remote state

### Why a template repository?

This repo is a **GitHub template repository**: the reusable EKS platform _without_ any application.
For each new project, "Use this template" creates a new repo with these files (but without the Git history),
and the application goes into that new repo (e.g. a MERN helpdesk first, later React + Java + Postgres).

- **In the template:** `infra/` (network, EKS, IAM, access entries), `platform/` (add-ons), Terraform workflows.
- **In each project repo:** `apps/`, the app's Kubernetes manifests in `k8s/`, the app's CI/CD.

In the template, `apps/` and `k8s/` are empty placeholders (only a `.gitkeep`).

**Rule:** nothing project-specific is hard-coded. Project name, cluster name, state bucket name and the
GitHub repo name (used in the OIDC trust policy, md 10.2) all come from variables.

**Trade-off:** a template is a copy. Later fixes in the template do not flow into projects created earlier.
(A possible fix later: versioned Terraform modules referenced by Git tag.)

### Why `infra/` and `platform/` are two separate Terraform roots

A **root** is a folder where you run `terraform init/plan/apply`. Each root has its **own state**.

| Root               | What it creates                                                            | Providers                   |
| ------------------ | -------------------------------------------------------------------------- | --------------------------- |
| `infra/bootstrap/` | The S3 bucket for the remote state                                         | `aws`                       |
| `infra/`           | VPC, EKS cluster, node groups, IAM roles, access entries, ECR              | `aws`                       |
| `platform/`        | Things running _inside_ the cluster: LB Controller, Karpenter, Gateway API | `aws`, `helm`, `kubernetes` |

**The main reason:** the `helm` and `kubernetes` providers need to connect to the cluster
(its endpoint and a token). In a single root, Terraform would have to configure these providers
_before_ the cluster exists. That is a chicken-and-egg problem. Two roots solve it:
first `infra/` creates the cluster, then `platform/` connects to it.

**Other benefits:**

- **Smaller blast radius:** a mistake in a Helm chart cannot destroy the VPC or the cluster.
- **Different lifecycles:** the cluster changes rarely, the platform add-ons change more often.
- **Faster plans:** each root only refreshes its own resources.

**Order:** create `bootstrap → infra → platform`, destroy in reverse: `platform → infra → bootstrap`.

### Why a separate `bootstrap/` for the state bucket?

Terraform stores its state in an S3 bucket, but the bucket itself must exist _before_ any root can use it.
A root cannot store its state in a bucket that it is about to create. So a tiny separate config creates the bucket
and keeps its own (small) state locally.

### `.gitkeep`

Git tracks files, not folders. An empty folder is invisible to Git, so an empty `.gitkeep` file keeps it.
It is a convention, not a Git feature. Delete it when the folder gets real files.

### `.gitignore`: what never goes into the repo (and why)

This repo is **public**: the code, the full Git history and the GitHub Actions logs are visible to everyone.

- `*.tfstate`: the state contains every attribute of every resource, sometimes secrets in plain text. It lives in S3.
- `*.tfvars`: real values (account ID, ARNs). Commit a `*.tfvars.example` with placeholders instead.
- `.env`, `*.pem`, `*.key`, kubeconfig: secrets and credentials. `!.env.example` is an exception (`!` = do not ignore).
- **`.terraform.lock.hcl` IS committed:** it pins the exact provider versions and hashes, so my machine and CI use the same provider.

Useful check: `git check-ignore -v -n <path>` shows which rule (file + line) ignores a path. `::` = not ignored.

**If a secret is ever committed:** deleting it in the next commit is not enough, because it stays in the history.
**Rotate the secret** (create a new one, revoke the old one).

### How this template repo was created

```bash
git init -b main                         # branch name "main" from the start (OIDC trusts refs/heads/main, md 10.2)
git add . && git status                  # always review the staged files before committing in a public repo
git commit -m "chore: repository skeleton for the EKS platform template"
gh repo create eks-platform-template --public --description "..." --source=. --remote=origin --push
gh repo edit --template                  # adds the "Use this template" button
gh repo view --json visibility,isTemplate,url
```

A template copies **files only**: no Git history, no settings, no rulesets, no Actions variables or secrets.
That is why the settings commands are in the README and must be run for every new repo.

### GitHub security settings: what each one protects against

| Setting                             | Protects against                                                           | Note                                              |
| ----------------------------------- | -------------------------------------------------------------------------- | ------------------------------------------------- |
| Secret scanning                     | A key already in the repo (scans the full history)                         | Detects after the fact                            |
| Push protection                     | A key being pushed at all                                                  | Prevents. More important than scanning            |
| Dependabot                          | Known vulnerabilities in dependencies (later: GitHub Actions versions too) |                                                   |
| `GITHUB_TOKEN` read-only by default | A workflow that forgets its `permissions:` block getting write access      | Least privilege on the GitHub side                |
| Fork PR approval                    | A stranger's PR running a modified workflow in my repo                     | Public repos can be forked by anyone              |
| Ruleset: no deletion, no force push | Rewriting the history of `main`                                            | Matters from phase 4: the OIDC role trusts `main` |

**Not yet enabled on purpose:** "require a pull request". It comes in phase 6, when `terraform plan` runs on PRs,
so the rule actually checks something.

**`gh api` flags:** `-f` sends a string, `-F` sends a typed value (`false` becomes a boolean, not `"false"`).
