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

### The bootstrap root (`infra/bootstrap/`)

**Flat on purpose, no module.** A module is worth it when it wraps a _unit_ with its own inputs and outputs
(e.g. "a VPC with subnets and NAT") or is reused. The bootstrap is ~6 resources, runs once, and must stay
fully independent: a change in a shared module must never break the foundation of every state.
Over-modularizing is a mistake too. (Provider configuration always lives in the root, never in a module.)

**Bucket name:** `<project>-tfstate-<account_id>-<region>`. S3 bucket names are global across _all_ AWS accounts,
so the account ID makes it unique. The `project_name` validation (3–20 chars) keeps the name under the 63-char limit.
`data "aws_caller_identity"` is safe here: the account ID is the same whoever runs Terraform
(unlike an admin list built from it, md 7.6).

**How the state bucket is protected:**

| Setting                                     | Protects against                                            |
| ------------------------------------------- | ----------------------------------------------------------- |
| Versioning                                  | A broken or overwritten state: old versions can be restored |
| Encryption (SSE-S3, `AES256`)               | Reading the state from the disk. Free (KMS would cost)      |
| Public access block (all four `true`)       | The bucket ever becoming public, even by mistake            |
| Lifecycle: old versions expire in 90 days   | The bucket growing forever                                  |
| Bucket policy: Deny without HTTPS           | Reading the state over an unencrypted connection            |
| `prevent_destroy` + `force_destroy = false` | Deleting the bucket with a `terraform destroy`              |

**The bucket policy, connected to the theory:**

- It is a **resource-based policy** (md 4.3): it lives on the bucket and says who can do what _with this bucket_.
  That is why it has a `principals` block (an identity-based policy has none).
- **Two resource ARNs** (md 4.2): `arn:...:bucket` is the bucket itself (e.g. `ListBucket`),
  `arn:...:bucket/*` is the objects in it (e.g. `GetObject` on the state file).
  Without `/*`, reading the state file over HTTP would **not** be denied.
- **Explicit Deny always wins** (md 4.4): not even an admin can read the state over HTTP.
- It does not conflict with `block_public_policy`: that only blocks policies that _allow_ public access.
  A Deny-only policy with `"*"` as principal makes nothing public.

**Since AWS provider v4,** bucket settings (versioning, encryption, lifecycle, policy) are **separate resources**,
linked with `bucket = aws_s3_bucket.tfstate.id`. Old examples still have them as blocks inside `aws_s3_bucket`.

**Things I learned from the first `plan`:**

- A data source is read when all its inputs are known. The policy document uses the bucket ARN
  (`known after apply`), so it is read **during apply**, not during plan.
- `tags_all` = the resource's own `tags` + the provider's `default_tags`.
- `terraform plan` alone only shows a plan; `apply` would plan again. The safe way (also in CI):
  `terraform plan -out=tfplan` then `terraform apply tfplan`. `tfplan` is git-ignored (it can contain secrets).

**`terraform.tfvars`** is loaded automatically; `terraform.tfvars.example` is not (it does not end in `.tfvars`).
That is also why the `*.tfvars` rule in `.gitignore` ignores the first and keeps the second.

**The bootstrap's local state is its only state.** It is git-ignored, so if it is lost, the bucket has to be
brought back with `terraform import`. To delete the bucket later: remove `prevent_destroy` first (on purpose).

**No apply yet.** Every step is checked with `validate` and `plan`. Before the first apply, a `teardown.sh`
will be written with the correct delete order. Until the bucket exists, the other roots use a git-ignored
`backend_override.tf` (local backend) for their plans.

---

## Phase 1: Network

### The `infra/` root backend: where the state lives

The S3 backend needs three things, and they come from two places:

| Setting  | Meaning                                        | Where it comes from                       |
| -------- | ---------------------------------------------- | ----------------------------------------- |
| `bucket` | **Which** S3 bucket                            | `backend.hcl` (project-specific)          |
| `key`    | **Which file** inside the bucket (like a path) | `versions.tf` (the same in every project) |
| `region` | The bucket's region                            | `backend.hcl` (project-specific)          |

One bucket holds the state of every root, each under its own `key`:

```text
<project>-tfstate-<account_id>-<region>/
├── infra/terraform.tfstate           key = "infra/terraform.tfstate"
├── infra/terraform.tfstate.tflock    the lock, only while a plan/apply is running
└── platform/terraform.tfstate        key = "platform/terraform.tfstate" (phase 5)
```

**Why the bucket is not written in the backend block (partial configuration):**

1. **No variables are allowed in a `backend` block.** Terraform reads the backend _before everything else_,
   even before variables: it has to know where the state is before it can do anything.
2. **This is a template:** a hard-coded bucket name would have to be edited in every new project,
   and my account ID would sit in a public repo.

So the block only has what is the same everywhere (`key`, `use_lockfile`, `encrypt`), and `init` gets the rest:

```bash
terraform init -backend-config=backend.hcl                                # locally: from a file
terraform init -backend-config="bucket=..." -backend-config="region=..."  # in CI: from flags (GitHub variables)
```

Analogy: the `backend "s3"` block is a pre-printed envelope ("registered, encrypted"); `backend.hcl` is the address
each project writes on it.

**`use_lockfile = true`:** while a `plan` or `apply` runs, Terraform puts a `.tflock` object next to the state.
A second run (e.g. CI at the same time) waits or fails, so the state cannot be corrupted.
Since Terraform 1.10 this works natively in S3; before, a DynamoDB table was needed for locking.

**Two `.hcl` files that have nothing in common** (`.hcl` is just the file format):

|                       | `.terraform.lock.hcl`              | `backend.hcl`                                   |
| --------------------- | ---------------------------------- | ----------------------------------------------- |
| Written by            | Terraform, automatically at `init` | Me, by hand                                     |
| Contains              | Exact provider versions and hashes | State bucket name and region                    |
| Loaded automatically? | Yes                                | **No**, only with `-backend-config=backend.hcl` |
| In Git?               | Yes                                | No (`backend.hcl.example` is)                   |

### `backend_override.tf`: local plans before the bucket exists

There is no apply yet, so the state bucket does not exist and `init` with the S3 backend would fail.
`backend_override.tf` replaces the backend with `backend "local" {}` on my machine only:

- Files ending in `_override.tf` are loaded **after** all other files, and their blocks **replace**
  the blocks with the same name (here: the `backend` block).
- It is git-ignored by the `*_override.tf` rule, so the repo always has the real S3 backend.
- **After the bootstrap apply:** delete it, then `terraform init -reconfigure -backend-config=backend.hcl`.

### One `.gitignore`, in the repo root

Git reads a `.gitignore` in **every** folder, but its rules only apply to that folder and below.
An `infra/.gitignore` would not protect `platform/backend.hcl`. So there is exactly one `.gitignore`, in the root.
How I noticed: `git check-ignore -v` printed `infra/.gitignore:11` instead of `.gitignore:11`.
