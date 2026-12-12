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

The ruleset has an empty `bypass_actors` list, so `"current_user_can_bypass": "never"`: the rule applies to me too,
even as the repo admin. Running the ruleset `POST` again would create a second ruleset: run it once per repo.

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

### Useful commands (phase 0)

```bash
# Git: which rule ignores a path? (file:line, "::" = not ignored; the path does not have to exist)
git check-ignore -v -n terraform.tfstate infra/terraform.tfvars .env.example

# GitHub: repo and settings
gh repo view --json visibility,isTemplate,url
gh api "repos/$REPO" --jq '.security_and_analysis'
gh api "repos/$REPO/actions/permissions/workflow"
gh api "repos/$REPO/rulesets" --jq '.[] | {name, enforcement}'

# AWS: who am I, and where do my credentials come from? (md 6.2, md 15.4)
aws sts get-caller-identity     # AIDA... = IAM user, AROA... / assumed-role/ = role
aws configure list              # profile, key source, default region

# Terraform: save the exact plan, apply exactly that
terraform plan -out=tfplan && terraform apply tfplan
terraform output -raw state_bucket_name   # -raw: no quotes, usable inside another command
```

WSL: `gh ... --web` needs `wslu` (`sudo apt update && sudo apt install wslu`) to open the Windows browser.

---

## Phase 1: Network

### The plan: what we build and why

The network is the layer under EKS. It decides the **network gate** of md chapter 2:
can a packet get from A to B at all (route tables, NAT, security groups)?

```text
VPC 10.0.0.0/16  (enable_dns_hostnames + enable_dns_support: EKS needs both)
│
├── Internet Gateway ─────────────── the door to the internet
│
├── public subnets (1 per AZ, /24) ──── route: 0.0.0.0/0 → Internet Gateway
│     • the NAT gateways live here
│     • internet-facing load balancers live here
│     • tag: kubernetes.io/role/elb = 1
│
└── private subnets (1 per AZ, /20) ─── route: 0.0.0.0/0 → NAT gateway (of the same AZ)
      • nodes and pods run here
      • tag: kubernetes.io/role/internal-elb = 1
      • tag: karpenter.sh/discovery = <cluster name>
```

| Decision                                      | Why                                                                                                    | md      |
| --------------------------------------------- | ------------------------------------------------------------------------------------------------------ | ------- |
| Nodes in **private** subnets                  | Not reachable from the internet. Outgoing traffic (ECR pull, AWS APIs) goes through NAT                | 2       |
| NAT gateway                                   | Without it private nodes cannot pull images: `ImagePullBackOff` with a **timeout**, not `AccessDenied` | 2, 14.1 |
| Private subnets are **large** (/20 = 4096 IP) | With the VPC CNI **every pod** gets a real VPC IP; a small subnet runs out fast                        | 8.1     |
| Public subnets are **small** (/24 = 256 IP)   | Only NAT gateways and load balancers live there                                                        | –       |
| `kubernetes.io/role/elb` / `internal-elb`     | The **LB Controller** finds the subnets for public / internal load balancers by these tags             | 11.1    |
| `karpenter.sh/discovery`                      | **Karpenter** finds the subnets for new nodes by this tag (`EC2NodeClass` `subnetSelectorTerms`)       | 13.4    |
| No `map_public_ip_on_launch`                  | Default `false`: an instance launched into a public subnet by mistake still gets no public IP          | –       |

### Decisions that cost money (in production)

| Setting              | My choice                  | Cheaper option           | Trade-off                                                                                               |
| -------------------- | -------------------------- | ------------------------ | ------------------------------------------------------------------------------------------------------- |
| `az_count`           | **3** (production pattern) | 2 (EKS needs at least 2) | More AZs = more resilience and more choice for Karpenter                                                |
| `single_nat_gateway` | **false** (one NAT per AZ) | true (one shared NAT)    | One NAT costs roughly $30–35/month + traffic. Shared NAT: if its AZ fails, no AZ can reach the internet |

In my earlier practice projects I always used one NAT. Here I use the production pattern on purpose;
the apply at the end runs for about an hour only, then everything is destroyed.

**The switch:** with `single_nat_gateway = true` the plan drops from 24 to 20 resources (2 EIPs and 2 NATs less).
The private route tables stay **one per AZ in both modes**: switching only changes the route target,
the route tables are not destroyed and re-created.

```text
single_nat_gateway = false (production)          single_nat_gateway = true (dev)
private-1a ─► NAT-1a ─┐                          private-1a ─┐
private-1b ─► NAT-1b ─┼─► IGW ─► internet        private-1b ─┼─► NAT-1a ─► IGW ─► internet
private-1c ─► NAT-1c ─┘                          private-1c ─┘
```

### CIDR math with `cidrsubnet()`

`cidrsubnet(prefix, newbits, netnum)` adds `newbits` bits to the prefix and returns the `netnum`-th block.

| Subnets | Formula                          | Result (3 AZs)                                 |
| ------- | -------------------------------- | ---------------------------------------------- |
| public  | `cidrsubnet(vpc_cidr, 8, i)`     | `10.0.0.0/24`, `10.0.1.0/24`, `10.0.2.0/24`    |
| private | `cidrsubnet(vpc_cidr, 4, i + 1)` | `10.0.16.0/20`, `10.0.32.0/20`, `10.0.48.0/20` |

The `+ 1` keeps them apart: all public subnets fit into `10.0.0.0/20`, the private ones start at the next /20.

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

### Variables: no defaults, everything in `terraform.tfvars`

- **No `default` in the root variables:** every decision is visible in one place (`terraform.tfvars`),
  nothing is hidden in the code. `terraform.tfvars.example` shows a new project exactly what to decide.
- **No `default` in the module variables either:** a module is an explicit contract. If the root forgets an input,
  `terraform validate` fails right away (`Missing required argument`), without any AWS call.
  With a default it would silently run with a wrong value (e.g. a wrong cluster name in the Karpenter subnet tag).
- **Each root has its own `terraform.tfvars`** and cannot see the other roots' variables.
  `project_name` is duplicated in `infra/bootstrap/` and `infra/` on purpose, and must be the same.
  _Idea for later:_ one shared `common.tfvars` used by every root (`terraform plan -var-file=../common.tfvars`).
- **An empty plan is a useful check:** before any resource exists, `No changes` proves that the provider can log in
  to AWS (the credential chain works, md 6.2) and that the variables are valid.

### Module structure

Terraform does **not** require any file names: it reads every `.tf` file in a folder together.
`main.tf` + `variables.tf` + `outputs.tf` is the recommended **standard module structure**;
`versions.tf` (`required_providers`: where the provider comes from, minimum version) is recommended too.

| File                 | Version constraint                   |
| -------------------- | ------------------------------------ |
| Root `versions.tf`   | `~>`: the root pins the exact range  |
| Module `versions.tf` | `>=`: the module only sets a minimum |

**Always run `init`, `plan`, `validate` from the root**, never inside a module folder.
`terraform fmt -recursive` also formats the `modules/` subfolders.

A resource's full address in the state includes the module: `module.network.aws_subnet.private["eu-west-1b"]`.
This is the address for `terraform state show` or `terraform import`.

### Terraform patterns used in the network module

**`for_each` on a map with AZ names as keys, not `count`.**
`count` uses indexes (`[0]`, `[1]`, `[2]`). Removing an item from the middle shifts every later index,
and Terraform would destroy and re-create those resources. With AZ names as keys
(`aws_subnet.private["eu-west-1b"]`), every subnet has a stable address.

```hcl
private_subnets = { for i, az in local.azs : az => cidrsubnet(var.vpc_cidr, 4, i + 1) }
```

- **The shared key is the "glue":** `aws_subnet.private` and `aws_route_table.private` both loop over
  `local.private_subnets`, so they have the same keys (AZ names). In the association,
  `aws_route_table.private[each.key]` means "the route table in the same AZ as this subnet".
- **`for_each = aws_subnet.public`:** a `for_each` resource is itself a map (same keys), so another resource
  can loop over it. `each.value` is then the whole subnet object (`each.value.id`).
- **`toset(...)`:** `for_each` only accepts a map or a set, not a list. In a set, `each.key` and `each.value`
  are the same. I use `each.key` everywhere, so in the whole module `each.key` always means "the AZ name".
- **Map to list for outputs:** `[for s in aws_subnet.private : s.id]` (the EKS module needs a list of IDs).
- **Conditional expression:** `var.single_nat_gateway ? [local.azs[0]] : local.azs` decides _how many_ NATs exist,
  another one decides _which_ NAT each private route points to.
- **`depends_on` only for hidden dependencies:** Terraform finds the order from references.
  The NAT gateway does not reference the Internet Gateway but needs it, so it gets `depends_on`.
- **`data "aws_availability_zones"`:** no hard-coded AZ names, so the template works in any region.
  `slice(names, 0, var.az_count)` takes the first N.

### Useful commands (phase 1)

```bash
# A short plan: only the resource addresses and the summary.
# -no-color is needed: colored output starts lines with invisible ANSI codes, so "^" does not match. CI uses it too.
terraform plan -no-color | grep -E '^\s+# |Plan:'

# Try functions without AWS (in the root folder; exit with `exit` or Ctrl+D)
terraform console
#   cidrsubnet("10.0.0.0/16", 4, 1)
#   [for i in range(3) : cidrsubnet("10.0.0.0/16", 4, i + 1)]
#   { for x in toset(["a", "b"]) : x => x }        # in a set, key == value

# Format every module too
terraform fmt -recursive
```

---

## Phase 2: EKS cluster

### The plan: three of the four bridges (md 6)

```text
                      AWS world (IAM)                                Kubernetes world (RBAC)
 ┌──────────────────────────────────────────┐          ┌─────────────────────────────────────────┐
 │ cluster IAM role  (eks.amazonaws.com)    │ ◄─ 1 ──  │ EKS control plane                       │
 │   AmazonEKSClusterPolicy                 │          │   authentication_mode = API             │
 │                                          │          │                                         │
 │ node IAM role  (ec2.amazonaws.com)       │ ◄─ 2 ──  │ kubelet on the node                     │
 │   WorkerNode, ECR PullOnly, SSM          │          │   EC2_LINUX access entry (EKS adds it)  │
 │                                          │          │                                         │
 │ me: IAM user                             │ ── 3 ──► │ access entry + ClusterAdmin policy      │
 │ developer role (optional)                │ ── 3 ──► │ access entry + Edit policy, namespace   │
 └──────────────────────────────────────────┘          └─────────────────────────────────────────┘
   (bridge 4: ServiceAccount → IAM role = Pod Identity, phase 3)
```

| Step | What                                                                                     | Where                     | md             |
| ---- | ---------------------------------------------------------------------------------------- | ------------------------- | -------------- |
| 2.1  | Cluster IAM role: trust `eks.amazonaws.com`, `AmazonEKSClusterPolicy`                    | `modules/eks/iam.tf`      | 4.2, 6.1       |
| 2.2  | Log group + EKS cluster: private subnets, `authentication_mode = API`, endpoint to my IP | `modules/eks/main.tf`     | 7.5, 7.6, 14.3 |
| 2.3  | Node IAM role (no CNI policy) + launch template (IMDSv2, hop limit 1)                    | `iam.tf`, `node_group.tf` | 8.2, 8.4       |
| 2.4  | System managed node group (Bottlerocket)                                                 | `node_group.tf`           | 8.3, 8.5, 13.4 |
| 2.5  | Access entries: fixed admin list + optional namespace editors                            | root `access.tf`          | 7.2, 7.4, 7.6  |

### Decisions and why

| Decision                                                                                           | Why                                                                                                                    | md        |
| -------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------- | --------- |
| Cluster role and node role **in the EKS module**, not in a separate `iam` module                   | They belong to the cluster: created and deleted with it. A module wraps one unit                                       | 12.2      |
| Access entries **in the root** (`access.tf`)                                                       | Who can enter the cluster is a project decision, and must be visible at a glance, not deep in a module                 | 7.6       |
| `bootstrap_cluster_creator_admin_permissions = false` + a **fixed admin list**                     | No hidden admin outside the state. Not from `aws_caller_identity`: then whoever runs Terraform would be the admin      | 7.6       |
| `authentication_mode = "API"`                                                                      | Access entries only, no `aws-auth` ConfigMap (one typo there could lock everyone out, and it was not visible in AWS)   | 7.5       |
| **No `AmazonEKS_CNI_Policy` on the node role**                                                     | Best practice: the VPC CNI gets its own role with Pod Identity (phase 3). The node role only has what the node needs   | 9.6, 12.3 |
| `AmazonEC2ContainerRegistryPullOnly` instead of `ReadOnly`                                         | Narrower: pull only, no listing                                                                                        | 8.2       |
| Launch template: `http_tokens = "required"`, `hop_limit = 1`                                       | Pods cannot reach the node role through IMDS. A broken Pod Identity fails fast instead of silently using the node role | 6.2, 8.4  |
| Public API endpoint only from **my IP** (`public_access_cidrs`, `0.0.0.0/0` blocked by validation) | Fully private needs a VPN or bastion; this is the practical middle ground                                              | 15.1      |
| Control plane logs `api`, `audit`, `authenticator`                                                 | The audit log shows who did what on the Kubernetes side: the last resort in debugging                                  | 14.3      |
| Log group created **before** the cluster, 7-day retention                                          | Otherwise EKS creates it with "never expire", and `destroy` leaves it behind (and it keeps costing money)              | –         |
| `bootstrap_self_managed_addons = false`                                                            | vpc-cni, coredns, kube-proxy come as **EKS managed addons** in phase 3, no mix of self-managed and managed versions    | 9.6       |
| `upgrade_policy = STANDARD`                                                                        | At the end of standard support EKS upgrades instead of moving to the more expensive extended support                   | –         |
| Kubernetes **1.37**                                                                                | The newest `STANDARD_SUPPORT` version (`aws eks describe-cluster-versions`)                                            | –         |
| System node group: Bottlerocket, `t3.medium`, 2–2–3, on-demand                                     | Small fixed group for platform components. Karpenter cannot run on nodes it launches itself                            | 13.4      |

### Bottlerocket vs Amazon Linux 2023

|                        | Amazon Linux 2023       | Bottlerocket                                                    |
| ---------------------- | ----------------------- | --------------------------------------------------------------- |
| What it is             | General-purpose Linux   | Minimal OS, only for running containers                         |
| Package manager, shell | Yes                     | **No**                                                          |
| Root file system       | Writable                | **Read-only** (immutable), SELinux enforcing                    |
| Updates                | Package by package      | The whole OS at once (A/B partitions), can be rolled back       |
| Attack surface         | Larger                  | Much smaller                                                    |
| Debugging on the node  | SSM → normal shell      | SSM → control container → admin container (disabled by default) |
| Disk for images        | Root volume `/dev/xvda` | **Data volume `/dev/xvdb`** (`/dev/xvda` is only the small OS)  |

The device name depends on the OS, so a `local` decides it:
`startswith(ami_type, "BOTTLEROCKET") ? "/dev/xvdb" : "/dev/xvda"`.
Resizing the wrong device would fail **silently**: the image volume would just stay small.
The CPU architecture of `ami_type` must match the instance type (`x86_64` → `t3.*`, `ARM_64` → `t4g.*`).

### Access entries: 401 vs 403 (md 7)

```text
IAM principal (me)
   │  aws eks get-token  →  a token from my current AWS identity
   ▼
access entry (STANDARD)        = guest list: may I come in?     missing → 401 Unauthorized
   ▼
access policy association      = what may I do inside?          too weak → 403 Forbidden
   AmazonEKSClusterAdminPolicy, scope cluster   ~ cluster-admin
   AmazonEKSEditPolicy, scope namespace         ~ edit, only in the listed namespaces
```

- **401:** check _who I am_ (`aws sts get-caller-identity`), then _is there an entry_ (`aws eks list-access-entries`).
- **403:** `kubectl auth whoami`, `kubectl auth can-i --list`, `aws eks list-associated-access-policies` (wrong policy or scope).
- An IAM policy like `AdministratorAccess` gives **no** rights inside the cluster. The two worlds are independent.
- **No node access entry in `access.tf`:** EKS creates the `EC2_LINUX` entry for a managed node group (md 8.3).
  Karpenter nodes will need one created by me (phase 5), otherwise they never become `Ready`.
- The admin ARN validation blocks the SSO trap: an access entry needs the role ARN **without** the
  `aws-reserved/sso.amazonaws.com/` path (md 7.6).

### Terraform patterns in phase 2

- **Hidden dependencies again:** the cluster and the node group reference the role ARN but **not** the policy
  attachment. Without `depends_on = [..._attachment]` Terraform could create them before the policy is attached,
  and on destroy remove the policy before they are gone.
- **A reference instead of `depends_on`:** in `access.tf` the association uses
  `aws_eks_access_entry.admin[each.key].principal_arn` (not `each.value`): same value, but the reference tells
  Terraform to create the entry first. Prefer a reference; `depends_on` only when there is nothing to reference.
- **Module output → module input:** `private_subnet_ids = module.network.private_subnet_ids`. This also tells
  Terraform that the network comes before the EKS cluster.
- **`object` variable:** the 6 settings of the node group in one variable. Fields of one object can be validated
  against each other (`min_size <= desired_size <= max_size`) in every Terraform version.
- **`contains([...], value)`** validates a value against an allowed list (`ami_type`).
- **`for_each` over a map with readable keys** (`worker`, `ecr_pull`, `ssm`) instead of ARNs:
  short, stable addresses like `aws_iam_role_policy_attachment.node["ecr_pull"]`.
- **Fixed base in the module, no extra variable:** the node policies every EKS node needs stay in the module.
  They are not a project decision, and a typo in tfvars would break the nodes. If a project ever needs extras,
  the usual pattern is `for_each = merge(local.base_policies, var.additional_policies)`: extras can be added,
  the base cannot be removed by mistake.
- **Optional resources:** `for_each` over an empty map (`namespace_editors = {}`) creates **zero** instances.

  | Pattern                          | When                             | Here                                  |
  | -------------------------------- | -------------------------------- | ------------------------------------- |
  | `for_each = <map>` (may be `{}`) | 0, 1 or more **named** instances | `namespace_editors`, admin list, NATs |
  | `count = var.x ? 1 : 0`          | one thing that **exists or not** | `enable_karpenter` (phase 5)          |

- **`name_prefix` on the launch template:** a unique suffix, so a replacement can be created before the old one
  is deleted, without a name conflict.
- **`version = latest_version`:** a launch template change creates a new version, and the node group rolls out
  new nodes one by one (`max_unavailable = 1`).

### Two kinds of "root"

| Term                      | Meaning                                                             | Here                                                          |
| ------------------------- | ------------------------------------------------------------------- | ------------------------------------------------------------- |
| **Repo root**             | The top folder of the Git repository                                | `eks-platform-template/` (`.gitignore`, `README.md`, `docs/`) |
| **Terraform root module** | The folder where `terraform init/plan` runs and which calls modules | `infra/` (and `infra/bootstrap/`, later `platform/`)          |
| **Child module**          | A module called by a root module                                    | `infra/modules/network`, `infra/modules/eks`                  |

`git add infra/` adds the whole Terraform root, its modules included. `git status` after `git add` shows the full
path of every file, so it is always clear where a change is.

### Useful commands (phase 2)

```bash
# Which Kubernetes versions are in standard support (extended support costs extra)?
aws eks describe-cluster-versions --query 'clusterVersions[?versionStatus==`STANDARD_SUPPORT`].clusterVersion' --output text

# My public IP, for public_access_cidrs (as /32)
curl -s https://checkip.amazonaws.com

# Only the access-related lines of the plan / only the outputs
terraform plan -no-color | grep -E '^\s+# .*access|Plan:'
terraform plan -no-color | grep -A3 'Changes to Outputs'

# After apply: connect kubectl, then check who I am in the cluster (md 7.1, 15.4)
$(terraform output -raw kubeconfig_command)
kubectl auth whoami
kubectl auth can-i --list
aws eks list-access-entries --cluster-name <cluster>
aws eks list-associated-access-policies --cluster-name <cluster> --principal-arn <arn>
```

---

## Phase 3: Addons and Pod Identity

### The plan: bridge 4, a pod gets its own IAM role (md 9)

```text
 pod (ServiceAccount: aws-node)                    AWS
   │ AWS SDK: AWS_CONTAINER_CREDENTIALS_FULL_URI
   ▼
 eks-pod-identity-agent (DaemonSet, hostNetwork, on every node)
   │ AssumeRoleForPodIdentity
   ▼
 EKS Auth API ── is there an association? cluster + kube-system + aws-node → role?
   │ yes
   ▼
 temporary credentials for the  <cluster>-vpc-cni  role  ──►  EC2 API (ENIs, IPs)
                               (trust: pods.eks.amazonaws.com, AmazonEKS_CNI_Policy)
```

| Addon                    | What it does                           | Calls AWS?                                            | Gets                                     | md  |
| ------------------------ | -------------------------------------- | ----------------------------------------------------- | ---------------------------------------- | --- |
| `eks-pod-identity-agent` | The Pod Identity agent on every node   | Yes, but the node role's `WorkerNodePolicy` is enough | nothing extra                            | 9.3 |
| `vpc-cni` (`aws-node`)   | Pod IPs, ENIs                          | **Yes**                                               | **own role**: `AmazonEKS_CNI_Policy`     | 9.6 |
| `kube-proxy`             | Service → pod routing on each node     | No                                                    | –                                        | 9.6 |
| `coredns`                | DNS inside the cluster                 | No                                                    | –                                        | 9.6 |
| `aws-ebs-csi-driver`     | EBS volumes for PersistentVolumeClaims | **Yes**                                               | **own role**: `AmazonEBSCSIDriverPolicy` | 9.6 |

### One generic trust policy, and who decides who gets the role

Every Pod Identity role has the **same** trust policy: `pods.eks.amazonaws.com`, `sts:AssumeRole` + `sts:TagSession`.
Nothing cluster-specific in it. `sts:TagSession` is needed because Pod Identity attaches session tags
(cluster, namespace, ServiceAccount), usable for ABAC (md 9.5).

|                                     | IRSA (md 9.2)                                          | Pod Identity (md 9.3)                          |
| ----------------------------------- | ------------------------------------------------------ | ---------------------------------------------- |
| Who decides which pod gets the role | The **trust policy** (`:sub` = the ServiceAccount)     | The **association** (cluster + namespace + SA) |
| Trust policy without a condition    | **Dangerous:** any pod of the cluster could assume it  | **Normal:** the generic trust is the design    |
| IAM OIDC provider                   | Needed (one per cluster)                               | Not needed                                     |
| Extra component                     | None                                                   | `eks-pod-identity-agent` addon                 |
| Where it works                      | Any Kubernetes with a public OIDC issuer, also Fargate | EKS on EC2 nodes only                          |
| Session tags (ABAC)                 | No                                                     | Yes                                            |

**The sensitive permission with Pod Identity:** `eks:CreatePodIdentityAssociation`. Whoever can create an association
can give any Pod Identity role to any ServiceAccount. `iam:PassRole` on the role is also required, which limits it.

### The order: a plan cannot show it

Because of `bootstrap_self_managed_addons = false` and no CNI policy on the node role, there is **no CNI**
until the `vpc-cni` addon exists. So the addons are in two groups:

```text
cluster
  │
  ├─► 1. BEFORE the node group (DaemonSets: "ready" even with 0 nodes)
  │      eks-pod-identity-agent, vpc-cni (+ Pod Identity role), kube-proxy
  │
  ├─► 2. the node group  (nodes start with the CNI already there → Ready)
  │
  └─► 3. AFTER the node group (Deployments: they need nodes, otherwise DEGRADED)
         coredns, aws-ebs-csi-driver (+ Pod Identity role)
```

| Wrong order                     | Symptom                                                                               |
| ------------------------------- | ------------------------------------------------------------------------------------- |
| Node group before `vpc-cni`     | Nodes start but stay `NotReady` (no CNI); the node group creation times out           |
| `coredns` before the node group | The addon is `DEGRADED` (nowhere to schedule its pods); Terraform waits until timeout |

The addons are **in the EKS module** (`addons.tf`), next to the node group, so plain `depends_on` sets the order:
the node group depends on `aws_eks_addon.before_compute`, `after_compute` depends on the node group.
`depends_on` also works **backwards on destroy**: the node group is deleted first, the CNI only after it.
(The `terraform-aws-modules/eks` module calls this `before_compute`.)

### Decisions and why

| Decision                                                                 | Why                                                                                             | md        |
| ------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------- | --------- |
| **Pod Identity**, not IRSA                                               | Recommended for new EKS clusters: no OIDC provider, generic trust, the binding is an AWS object | 9.4       |
| VPC CNI with **its own role**, not on the node role                      | The node role only has what the node needs; the CNI's rights belong to the `aws-node` pod only  | 9.6, 12.3 |
| **One role per addon**, not one shared role                              | "A role belongs to an identity, not to a permission." Shared: the CNI could delete EBS volumes  | 12.2      |
| Addon roles in the EKS module, from one map (`for_each`)                 | A new addon with AWS rights = one new line (md 13.3 pattern)                                    | 13.3      |
| The role via the addon's `pod_identity_association` block                | The addon and its association are created and deleted together                                  | 9.6       |
| `resolve_conflicts_on_create/update = "OVERWRITE"`                       | If something with the same name already exists, the addon takes it over instead of failing      | –         |
| Addon versions: `data "aws_eks_addon_version"` with `most_recent = true` | See below                                                                                       | –         |
| Default `gp3` StorageClass **not here**                                  | It is a Kubernetes object, needs the `kubernetes` provider: `platform/` root (phase 5)          | –         |

**Addon versions, option A (chosen) vs B:**

|        | A: `most_recent = true` (chosen)                                   | B: pinned versions in tfvars     |
| ------ | ------------------------------------------------------------------ | -------------------------------- |
| Pro    | The template is always fresh, nothing hard-coded goes stale        | Fully predictable                |
| Con    | A plan can show an upgrade when a new version appears              | Versions must be tracked by hand |
| Safety | The plan is the approval point: nothing changes without showing up | –                                |

`kubernetes_version = var.kubernetes_version` in the data source, **not** `aws_eks_cluster.this.version`:
the variable is known at plan time, so the plan shows the real versions. The cluster attribute is
`known after apply` (no cluster yet), so the data source would be read only during apply, and every
`addon_version` would be `known after apply` (the bootstrap lesson again).

### ServiceAccount names are fixed by AWS

`aws-node` and `ebs-csi-controller-sa` are **not** my choice: the addon creates these ServiceAccounts in `kube-system`.
The association only tells EKS "give this role to that (existing) ServiceAccount".

**What a typo would do** (md 9.7, md 6.2):

```text
association: kube-system / aws-nodee → role       (typo, no such ServiceAccount)
pod:         kube-system / aws-node
  → the pod gets NO Pod Identity credentials
  → the SDK goes on along the credential chain to IMDS (for the node role)
  → hop limit 1 → timeout → the CNI cannot get IPs → nodes NotReady
```

The hop limit makes it fail **fast**, but `plan` cannot catch it: Terraform does not know which ServiceAccounts exist.
Check the real names with the AWS CLI (see Useful commands).

|                                | Addon (VPC CNI, EBS CSI)         | My own app (project repo)                                                                    |
| ------------------------------ | -------------------------------- | -------------------------------------------------------------------------------------------- |
| Who creates the ServiceAccount | The addon, with a **fixed name** | **Me**, in the manifest                                                                      |
| Can I choose the name?         | No                               | Yes, but the association and the Deployment's `serviceAccountName` must use the **same** one |

### Terraform patterns in phase 3

- **Why no `flatten` here** (unlike md 13.3 and my exam task `not_scaling_iam.tf`): there, one role could have
  **several** policies, so "role × policy" pairs had to be flattened into one map. Here every role has exactly
  **one** policy, so a simple `for_each` is enough. With several policies per role, `flatten` would come back.
- **`dynamic` block:** creates a nested block 0 or 1 times (or N times).

  ```hcl
  dynamic "pod_identity_association" {
    for_each = each.value.pod_role == null ? [] : [each.value.pod_role]   # [] → 0 blocks, ["vpc-cni"] → 1 block
    content {
      role_arn = aws_iam_role.addon[pod_identity_association.value].arn  # iterator name = block name
    }
  }
  ```

  The block-level version of `count = x ? 1 : 0`.

- **`null` as "not set":** `pod_role = null` means "this addon gets no role".
- **A field that links two maps:** the addon is called `aws-ebs-csi-driver`, its role key is `ebs-csi`
  (shorter, it goes into the role name). The `pod_role` field connects them.

### Useful commands (phase 3)

```bash
# Newest addon version for my Kubernetes version, saved into a shell variable.
# $( ... ) = command substitution: runs the inner command and uses its output.
VER=$(aws eks describe-addon-versions --addon-name aws-ebs-csi-driver --kubernetes-version 1.37 \
  --query 'addons[0].addonVersions[0].addonVersion' --output text)
echo "$VER"

# Which ServiceAccount does the addon use, and which AWS managed policy does AWS recommend for it?
aws eks describe-addon-configuration --addon-name aws-ebs-csi-driver --addon-version "$VER" \
  --query 'podIdentityConfiguration'

# Plan lines for the addons, with the real versions and ServiceAccounts
terraform plan -no-color | grep -E '^\s+# .*eks_addon|Plan:'
terraform plan -no-color | grep -E 'addon_version|service_account'

# After apply (md 14.2): is the association there, and does the pod really use its own role?
aws eks list-pod-identity-associations --cluster-name <cluster> --namespace kube-system
aws eks describe-addon --cluster-name <cluster> --addon-name vpc-cni --query 'addon.status'
kubectl get pods -n kube-system
kubectl exec -n kube-system <aws-node-pod> -c aws-node -- env | grep AWS_CONTAINER_CREDENTIALS_FULL_URI
```

**Bash pitfall:** never type a placeholder like `<the version>` into a command: `<` is input redirection
("read from the file called `the`"). Use a variable instead.

---

## Phase 4: ECR and GitHub OIDC

### The plan: an external system gets AWS access without stored keys (md 10)

```text
GitHub Actions workflow  (permissions: id-token: write)
   │ 1. gets an OIDC token from GitHub
   │    sub = "repo:<owner>/<repo>:pull_request" | ":environment:production" | ":ref:refs/heads/main"
   │    aud = "sts.amazonaws.com"
   ▼
AWS STS  AssumeRoleWithWebIdentity
   │ 2. is the token genuine?            → IAM OIDC provider (token.actions.githubusercontent.com)
   │ 3. trust policy: do sub and aud match? → only THIS repo, only THIS situation
   ▼
temporary credentials (about 1 hour) for ONE role
   ├──► AWS API (Terraform, ECR push)   the role's IAM policies
   └──► EKS API (kubectl / helm)        access entry for the role (md 7)
```

### Three CI roles, three situations (md 10.2)

| Role                     | When                                   | `sub` in the trust policy            | AWS permissions                                       | Cluster                     |
| ------------------------ | -------------------------------------- | ------------------------------------ | ----------------------------------------------------- | --------------------------- |
| `<project>-gha-plan`     | `terraform plan` on pull requests      | `repo:<repo>:pull_request`           | `ReadOnlyAccess` + inline: write `*.tflock`           | none                        |
| `<project>-gha-apply`    | `terraform apply`, only after approval | `repo:<repo>:environment:production` | `AdministratorAccess`                                 | access entry + ClusterAdmin |
| `<project>-gha-ecr-push` | build and push images from `main`      | `repo:<repo>:ref:refs/heads/main`    | inline: push only, only to the project's repositories | none                        |

- **`sub` with a GitHub environment:** if a job uses `environment: production`, the token's `sub` is
  `repo:<repo>:environment:production`, **not** the branch. Required reviewers can be set on an environment (phase 6),
  so the apply role trusts the environment: an apply can only run after someone approves it.
- **Why apply is admin:** Terraform creates IAM roles, VPCs, EKS…; an exact least-privilege policy for that is very hard
  to write and maintain (md 10.2: "the infra repo: often admin"). The protection is in the **trust policy**:
  only this repo, only the `production` environment, only after approval. A stronger option for later:
  a **permission boundary** on the role (md 4.3).
- **Why a separate read-only plan role:** anyone with write access can open a PR, and a PR can change the workflow file
  too. With admin rights a malicious PR could do anything in AWS; with read-only rights the worst case is reading.
  Trade-off: `ReadOnlyAccess` can read everything in the account (e.g. any S3 object); in production I would narrow it.
- **The plan role still writes:** `use_lockfile` (phase 1) makes `terraform plan` create a `.tflock` object,
  so it gets a narrow inline policy for `*.tflock` only, not for the state itself.
- **Both conditions are required (md 4.5):** without `aud`, a token meant for another service would work;
  without `sub`, **any repo on GitHub** could assume the role.
- **A fork cannot use the roles:** a workflow in `hacker/eks-platform-template` gets `sub = repo:hacker/...`,
  which does not match `StringEquals`. (Fork PR workflows also cannot request an OIDC token by default.)

### Trust document vs permission document

Both are made by `data "aws_iam_policy_document"`, but they answer different questions:

|              | Trust document (`ci_trust`)              | Permission document (`ecr_push`)                   |
| ------------ | ---------------------------------------- | -------------------------------------------------- |
| Question     | **WHO** can assume the role?             | **WHAT** can it do, and **ON WHAT**?               |
| Goes into    | `aws_iam_role.assume_role_policy`        | `aws_iam_role_policy` (inline) or `aws_iam_policy` |
| `principals` | **yes** (Federated: the GitHub provider) | **no**: the principal is whoever it is attached to |
| `actions`    | only `sts:AssumeRoleWithWebIdentity`     | `ecr:PutImage`, …                                  |
| `resources`  | none (the role itself is the resource)   | the repository ARNs                                |
| `condition`  | `:aud` and `:sub`                        | none here                                          |

### Attachment vs inline policy: similar names, different meaning

|                       | `aws_iam_role_policy_attachment`                       | `aws_iam_role_policy`                               |
| --------------------- | ------------------------------------------------------ | --------------------------------------------------- |
| What it is            | **Attaches** an existing, standalone policy            | **Is** the policy content, inside the role (inline) |
| Input                 | only a `policy_arn`                                    | a `policy` JSON                                     |
| The policy has an ARN | yes (AWS or customer managed)                          | no                                                  |
| Here                  | `ReadOnlyAccess`, `AdministratorAccess`, node policies | `*.tflock` write, ECR push                          |

Inline fits the two narrow rights: each belongs to one role, is cut to this project, and is not reused (md 4.3).

### ECR decisions

| Setting                | Value                                                         | Why                                                                                                                                  |
| ---------------------- | ------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| Name                   | `<project>/<repository>`                                      | The project name groups the repositories                                                                                             |
| `image_tag_mutability` | `IMMUTABLE`                                                   | A pushed tag can never be overwritten: what was deployed is traceable to the commit. CI tags with the **commit SHA**, never `latest` |
| `scan_on_push`         | `true`                                                        | Basic vulnerability scan on every push, free                                                                                         |
| Encryption             | `AES256`                                                      | Free; KMS would cost money                                                                                                           |
| Lifecycle policy       | untagged after 7 days, at most 30 images                      | ECR storage costs money and never cleans itself. The `tagStatus = "any"` rule must have the lowest priority (highest number)         |
| `force_delete`         | `false` in the example (production), `true` in my test tfvars | `false`: destroy fails while images exist, images are never lost by accident. `true`: the 1-hour test env must be fully destroyable  |
| Repository policy      | none                                                          | The nodes pull with the node role (`ecr_pull`) in the **same** account. Only another account would need one (md 4.3, 14.1)           |

The lifecycle policy is written with `jsonencode()` (HCL → JSON, no hand-written JSON string).
`data "aws_iam_policy_document"` is for IAM policies only; an ECR lifecycle policy is a different format.

### The OIDC provider already existed: `count` + `one()`

There is only **one** GitHub OIDC provider per account, and mine already existed (from an earlier project):

```hcl
resource "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 1 : 0      # exists or not: count, not for_each
  # ...
}
data "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 0 : 1      # the mirror image
  url   = "https://token.actions.githubusercontent.com"
}
locals {
  # [*] = splat: list of ARNs (0 or 1 element); one() = its only element (null if empty)
  oidc_provider_arn = var.create_oidc_provider ? one(aws_iam_openid_connect_provider.github[*].arn) : one(data.aws_iam_openid_connect_provider.github[*].arn)
}
```

- A looked-up provider is **not in my state**: my `destroy` does not delete it (good).
- But if the project that owns it destroys it, my CI roles stop working.
- No `thumbprint_list` needed anymore: AWS trusts GitHub's certificate authority directly.

### The caller vs the user of a permission (md 4.6)

`eks:CreatePodIdentityAssociation` and `iam:PassRole` are needed by **whoever calls the API** and assigns a role
(now: Terraform with my IAM user; later: the CI apply role), **not** by whoever uses the role afterwards
(the pod, the EC2 instance). That is why they do not appear in my code: the code **uses** these permissions,
it does not **grant** them. They would appear in a policy for a narrower identity, e.g. a developer role that may
pass only `team-a-*` roles, only to `pods.eks.amazonaws.com` (`iam:PassedToService` condition, md 4.6).
`iam:PassRole` comes into the code in phase 5: the Karpenter controller passes the node role to new EC2 instances.

### `for_each` keys must be known at plan time, values may be unknown

The CI apply role also needs cluster admin, but its ARN is `known after apply` until the first apply.

```hcl
# WRONG: in a set the element is also the key, and one element is unknown
for_each = setunion(var.cluster_admin_principal_arns, [module.github_oidc.role_arns["apply"]])
# Error: Invalid for_each argument ... cannot determine the full set of keys

# RIGHT: a map with static keys; only the VALUE is unknown
cluster_admins = merge(
  { for arn in var.cluster_admin_principal_arns : arn => arn },   # people: key = the ARN (known)
  { gha-apply = module.github_oidc.role_arns["apply"] },          # CI: fixed key, unknown value
)
```

```text
local.cluster_admins (terraform console):
{
  "arn:aws:iam::<account>:user/<me>" = "arn:aws:iam::<account>:user/<me>"
  "gha-apply"                        = (known after apply)
}
keys(local.cluster_admins) = ["arn:aws:iam::<account>:user/<me>", "gha-apply"]   ← both known: enough for for_each
```

- The error message itself suggests the fix: _"use a map value where the keys are defined statically"_.
- `principal_arn = each.value`: now the key (`gha-apply`) and the value (the ARN) are **different**, so the value is right.
- My own entry keeps its address (the ARN is still its key), so an existing cluster would not re-create it.

### Why the plan role gets no cluster access (decided in phase 6)

A `platform/` plan would need to read the cluster, but Helm stores its releases in **Secrets**, and
`AmazonEKSViewPolicy` (≈ `view`) cannot read Secrets (md 7.2). Secret read access for a role that runs PR code
would expose the secrets. So for now: no cluster access for the plan role.

### Useful commands (phase 4)

```bash
# Is there already a GitHub OIDC provider in this account? (only one allowed)
aws iam list-open-id-connect-providers

# The three sub conditions in the plan
terraform plan -no-color | grep -E 'token.actions.githubusercontent.com:sub' -A3

# Look at a local value / its keys without AWS (unknown values show as "known after apply")
terraform console
#   local.cluster_admins
#   keys(local.cluster_admins)

# After apply: the CI role ARNs for the GitHub repository variables (phase 6)
terraform output ci_role_arns

# After apply: is the CI apply role in the cluster?
aws eks list-access-entries --cluster-name <cluster>
```
