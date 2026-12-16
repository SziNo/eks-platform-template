# Learning notes

Theory and structure behind this project: the _why_, not the _how to run it_ (that is in the README).
References like "md 7.3" point to chapters of my EKS permissions study guide.

---

## Phase 0: Repository and remote state

### Why a template repository?

This repo is a **GitHub template repository**: the reusable EKS platform _without_ any application.
For each new project, "Use this template" creates a new repo with these files (but without the Git history),
and the application goes into that new repo (e.g. a MERN helpdesk first, later React + Java + Postgres).

- **In the template:** `terraform/infra/` (network, EKS, IAM, access entries), `terraform/platform/` (add-ons), Terraform workflows.
- **In each project repo:** `apps/`, the app's Kubernetes manifests in `k8s/`, the app's CI/CD.

In the template, `apps/` and `k8s/` are empty placeholders (only a `.gitkeep`).

**Rule:** nothing project-specific is hard-coded. Project name, cluster name, state bucket name and the
GitHub repo name (used in the OIDC trust policy, md 10.2) all come from variables.

**Trade-off:** a template is a copy. Later fixes in the template do not flow into projects created earlier.
(A possible fix later: versioned Terraform modules referenced by Git tag.)

### Why `terraform/infra/` and `terraform/platform/` are two separate Terraform roots

A **root** is a folder where you run `terraform init/plan/apply`. Each root has its **own state**.

| Root                   | What it creates                                                            | Providers                   |
| ---------------------- | -------------------------------------------------------------------------- | --------------------------- |
| `terraform/bootstrap/` | The S3 bucket for the remote state                                         | `aws`                       |
| `terraform/infra/`     | VPC, EKS cluster, node groups, IAM roles, access entries, ECR              | `aws`                       |
| `terraform/platform/`  | Things running _inside_ the cluster: LB Controller, Karpenter, Gateway API | `aws`, `helm`, `kubernetes` |

**The main reason:** the `helm` and `kubernetes` providers need to connect to the cluster
(its endpoint and a token). In a single root, Terraform would have to configure these providers
_before_ the cluster exists. That is a chicken-and-egg problem. Two roots solve it:
first `terraform/infra/` creates the cluster, then `terraform/platform/` connects to it.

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

### The bootstrap root (`terraform/bootstrap/`)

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
git check-ignore -v -n terraform.tfstate terraform/infra/terraform.tfvars .env.example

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

### The `terraform/infra/` root backend: where the state lives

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
A `.gitignore` inside `terraform/infra/` would not protect `terraform/platform/backend.hcl`. So there is exactly one `.gitignore`, in the root.
How I noticed: `git check-ignore -v` printed `infra/.gitignore:11` instead of `.gitignore:11`
(this was before the restructure, when the root was still `infra/`).

### Variables: no defaults, everything in `terraform.tfvars`

- **No `default` in the root variables:** every decision is visible in one place (`terraform.tfvars`),
  nothing is hidden in the code. `terraform.tfvars.example` shows a new project exactly what to decide.
- **No `default` in the module variables either:** a module is an explicit contract. If the root forgets an input,
  `terraform validate` fails right away (`Missing required argument`), without any AWS call.
  With a default it would silently run with a wrong value (e.g. a wrong cluster name in the Karpenter subnet tag).
- **Each root has its own `terraform.tfvars`** and cannot see the other roots' variables.
  `project_name` is duplicated in `terraform/bootstrap/` and `terraform/infra/` on purpose, and must be the same.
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

| Term                      | Meaning                                                             | Here                                                                         |
| ------------------------- | ------------------------------------------------------------------- | ---------------------------------------------------------------------------- |
| **Repo root**             | The top folder of the Git repository                                | `eks-platform-template/` (`.gitignore`, `README.md`, `docs/`)                |
| **Terraform root module** | The folder where `terraform init/plan` runs and which calls modules | `terraform/infra/` (and `terraform/bootstrap/`, later `terraform/platform/`) |
| **Child module**          | A module called by a root module                                    | `terraform/infra/modules/network`, `terraform/infra/modules/eks`             |

`git add terraform/infra/` adds the whole Terraform root, its modules included. `git status` after `git add` shows the full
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

| Decision                                                                 | Why                                                                                              | md        |
| ------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------ | --------- |
| **Pod Identity**, not IRSA                                               | Recommended for new EKS clusters: no OIDC provider, generic trust, the binding is an AWS object  | 9.4       |
| VPC CNI with **its own role**, not on the node role                      | The node role only has what the node needs; the CNI's rights belong to the `aws-node` pod only   | 9.6, 12.3 |
| **One role per addon**, not one shared role                              | "A role belongs to an identity, not to a permission." Shared: the CNI could delete EBS volumes   | 12.2      |
| Addon roles in the EKS module, from one map (`for_each`)                 | A new addon with AWS rights = one new line (md 13.3 pattern)                                     | 13.3      |
| The role via the addon's `pod_identity_association` block                | The addon and its association are created and deleted together                                   | 9.6       |
| `resolve_conflicts_on_create/update = "OVERWRITE"`                       | If something with the same name already exists, the addon takes it over instead of failing       | –         |
| Addon versions: `data "aws_eks_addon_version"` with `most_recent = true` | See below                                                                                        | –         |
| Default `gp3` StorageClass **not here**                                  | It is a Kubernetes object, needs the `kubernetes` provider: `terraform/platform/` root (phase 5) | –         |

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

A `terraform/platform/` plan would need to read the cluster, but Helm stores its releases in **Secrets**, and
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

---

## Phase 5: Platform root (LB Controller, Karpenter, Gateway API, StorageClass)

### The plan: everything that runs INSIDE the cluster, with its AWS rights

```text
terraform/platform/  (aws + helm + kubernetes providers; state key in the bucket: platform/terraform.tfstate)
│
├── modules/lb-controller ── RBAC (chart) + IAM role (Pod Identity, customer managed policy from the official JSON)
│      watches Services / Ingresses / Gateway objects → creates NLB / ALB in AWS (tag-scoped, md 4.5)
│
├── modules/karpenter  (count = enable_karpenter)
│      node role + EC2_LINUX access entry (WE create it, md 8.3) + discovery tag on the cluster SG
│      SQS queue + EventBridge rules (interruption warnings)
│      controller role (Pod Identity) + 6 policies, iam:PassRole ONLY the node role (md 4.6)
│      Helm: Karpenter (OCI) + local chart karpenter-nodes (EC2NodeClass + NodePool)
│      the controller runs on the SYSTEM node group (nodeSelector node-role=system)
│
├── storage.tf ── default gp3 StorageClass for the EBS CSI driver (phase 3)
│
└── gateway.tf ── Envoy Gateway (RBAC only, NO IAM role) + local chart platform-gateway
       EnvoyProxy (NLB annotations) → the LB Controller creates the NLB; GatewayClass; Gateway (allowedRoutes)
```

**Limit:** this root can only be checked with `terraform validate` (and the charts with `helm lint` / `helm template`)
until `terraform/infra/` is applied. The `helm` and `kubernetes` providers connect to the cluster during `plan`, and
`data "aws_eks_cluster"` fails if the cluster does not exist. That is exactly why there are two roots.
Order at the end: `bootstrap` → `infra` apply → `platform` plan + apply.

### Structure: modules for units, flat files for small things

| Part          | Form                    | Why                                                                                    |
| ------------- | ----------------------- | -------------------------------------------------------------------------------------- |
| LB Controller | module                  | A unit: IAM policy + role + association + Helm release                                 |
| Karpenter     | module with **`count`** | A big unit; one `count = var.enable_karpenter ? 1 : 0` switches 15+ resources on / off |
| StorageClass  | flat file               | One resource                                                                           |
| Gateway       | flat file + local chart | Two Helm releases, no AWS part                                                         |

- **Module-level `count`:** without it every resource would need its own `count` and every reference a `[0]`.
  With it: `module.karpenter[0].<output>`.
- **A chart lives next to the code that installs it:** `modules/karpenter/charts/karpenter-nodes` (the module
  installs it, so the module stays self-contained), `terraform/platform/charts/platform-gateway` (the root `gateway.tf` installs it).
- _Alternative:_ md 13.2 shows flat files for the whole platform root (a simpler sketch). Modules are better here
  because of the Karpenter switch and to keep each component in one place.

### How Terraform logs in to the cluster

```hcl
exec = {
  api_version = "client.authentication.k8s.io/v1beta1"
  command     = "aws"
  args        = ["eks", "get-token", "--cluster-name", var.cluster_name, "--region", var.region]
}
```

- The same login as `kubectl` (md 7.1): every request gets a fresh token (valid 15 minutes) made from the
  **current** AWS identity. Locally that is me, in CI the apply role. That is why the CI apply role needs an access entry.
- `cluster_ca_certificate` (base64-decoded) lets Terraform trust the API server's TLS certificate.
- helm provider 3.x: `kubernetes = { ... }` is an **object attribute**; the kubernetes provider uses **blocks**.
  One `local` feeds both.
- kubernetes provider **3.x**: always the `_v1` resources (e.g. `kubernetes_storage_class_v1`); the old unversioned
  names are the kind of thing a major version removes.
- `cluster_name` is a **variable** (from `infra: terraform output -raw cluster_name`), not a copied formula,
  so a naming change in `terraform/infra/` cannot silently break the link.

### AWS Load Balancer Controller

| Decision                                                        | Why                                                                                                                  | md       |
| --------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------- | -------- |
| Own code (not a community module)                               | Learning; and the customer managed policy pattern                                                                    | 4.3      |
| **Customer managed** policy from the official `iam_policy.json` | Long and versioned: a standalone object. Its ARN has MY account ID, not `aws`                                        | 4.3      |
| `iam_policy.json` downloaded for the chart's **app** version    | The policy changes with the controller: chart version, app version and policy file move together                     | –        |
| `region` and `vpcId` in the chart values                        | The controller would read them from IMDS, but **hop limit 1** (phase 2) blocks pods: it would time out and not start | 8.4      |
| No `eks.amazonaws.com/role-arn` annotation                      | That is IRSA (md 9.2); Pod Identity uses the association                                                             | 9.2, 9.3 |
| `depends_on` the association                                    | Credentials are set up when a pod is created: the association must exist first                                       | 9.7      |
| `replicaCount = 2`, `nodeSelector node-role=system`             | Its webhooks must not be a single point of failure; platform components run on the system nodes                      | –        |

**Tag conditions in the official policy** (md 4.5):

| Key                         | Means                                                  |
| --------------------------- | ------------------------------------------------------ |
| `aws:RequestTag/<key>`      | the tag the **request** wants to put on a new resource |
| `aws:ResourceTag/<key>`     | the tag **already on** an existing resource            |
| `Null … "false"` / `"true"` | the tag is **present** / **missing**                   |

So the controller can only modify and delete load balancers that carry its cluster tag, and cannot put that tag
onto someone else's resource to "adopt" it.

### LB Controller vs Karpenter: independent, but built the same way

|                       | AWS Load Balancer Controller                         | Karpenter                                 |
| --------------------- | ---------------------------------------------------- | ----------------------------------------- |
| Watches in Kubernetes | `Service` (LoadBalancer), `Ingress`, Gateway objects | **Pending pods** that do not fit anywhere |
| Creates in AWS        | **load balancers** (NLB, ALB), target groups         | **EC2 instances** (nodes)                 |
| Gate (md 2)           | traffic can **get in** to the cluster                | pods have **somewhere to run**            |

Both: a controller pod, its own IAM role with Pod Identity, a Helm chart. Dependencies in this root:

```text
LB Controller ◄── Envoy Gateway (needs an NLB in front of its proxy)   → gateway depends_on the LB Controller
Karpenter          independent                                          → needs the system nodes and the CNI
gp3 StorageClass   independent                                          → needs the EBS CSI driver (phase 3)
```

### Karpenter: own code, four parts

**Decision:** own code. _Alternative:_ the `terraform-aws-modules/eks` Karpenter submodule (md 13.4 suggests it
because the controller policy is long and changes with versions). I chose own code to learn every piece;
the price is that I have to compare the policies with the official template at every Karpenter upgrade.

| File              | What                                                                                                      | md            |
| ----------------- | --------------------------------------------------------------------------------------------------------- | ------------- |
| `node.tf`         | node role (separate from the system nodes), **`EC2_LINUX` access entry**, discovery tag on the cluster SG | 8.2, 8.3, 8.5 |
| `interruption.tf` | SQS queue + queue policy + 4 EventBridge rules                                                            | 4.3           |
| `controller.tf`   | 6 customer managed policies, controller role, association                                                 | 4.5, 4.6, 9.3 |
| `helm.tf`         | Karpenter chart (OCI) + local `karpenter-nodes` chart                                                     | 13.4          |

**`node.tf`:**

- A **separate** node role: another group of nodes = its own identity (md 8.5, 12.2).
- **The `EC2_LINUX` access entry is created by me.** For the managed node group EKS did it (phase 2); for Karpenter
  nobody does. Without it the instances start in EC2 (and cost money) but never appear in `kubectl get nodes`:
  the kubelet gets 401 (md 8.3, md 14.1).
- `aws_ec2_tag` adds ONE tag to a resource created by someone else (the cluster SG made by EKS), without Terraform
  taking over the whole resource. Importing the SG would make Terraform fight with EKS over it.

**`interruption.tf`:** AWS warns in advance (spot interruption ~2 min, rebalance recommendation, instance state
change, scheduled maintenance via AWS Health), EventBridge rules forward the events to SQS, Karpenter drains the node.

- The **queue policy is a resource-based policy** (md 4.3) with a **service principal** (`events.amazonaws.com`, md 4.1),
  plus the same `aws:SecureTransport` Deny as the state bucket.
- The **read** right is in the controller role's identity-based policy. Within one account, one side allowing it
  is enough (md 4.4); "both sides must allow" only applies **across accounts**.
- `message_retention_seconds = 300`: a 2-minute warning is useless after 5 minutes.

**`controller.tf`: how the policies are scoped.** Karpenter tags everything it creates
(`kubernetes.io/cluster/<cluster>=owned`, `eks:eks-cluster-name`, `karpenter.sh/nodepool`), and the policies only
allow actions on resources with these tags.

| Condition operator                          | Meaning                                                          |
| ------------------------------------------- | ---------------------------------------------------------------- |
| `StringEquals` / `StringLike`               | exact match / pattern with `*` (e.g. "the nodepool tag exists")  |
| `StringEqualsIfExists`                      | checked only if the key is in the request                        |
| `ForAllValues:StringEquals` + `aws:TagKeys` | EVERY tag key in the request must be in the list                 |
| `aws:RequestedRegion`                       | limits actions that cannot be limited to resources (`Describe*`) |
| `iam:PassedToService`                       | PassRole only to a given service (here: `ec2.amazonaws.com`)     |

- **`iam:PassRole` only on the Karpenter node role** (md 4.6): without it Karpenter could launch an instance with
  any role, e.g. an admin role. The theoretical example of phase 4 is real code here.

**Six policies, not one: a hidden AWS limit.** A managed policy can be at most **6144 characters**. One policy with
all 18 statements would exceed it, and the **apply** would fail (`LimitExceeded`) — neither `validate` nor `plan`
can show this. The official template splits the rights by responsibility, and so do I:
`node-lifecycle`, `iam-integration`, `eks-integration`, `interruption`, `zonal-shift`, `resource-discovery`.
A role can have 10 managed policies by default.

**How I checked my policy against the official one** (this found 2 statements I did not know about:
`AllowUnscopedInstanceProfileListAction` and `AllowZonalShiftStatusReadOnly`, and the 6-policy split):

```bash
# The official CloudFormation template for the chart version in use
curl -fsSL -o /tmp/karpenter-cfn.yaml \
  "https://raw.githubusercontent.com/aws/karpenter-provider-aws/v<version>/website/content/en/preview/getting-started/getting-started-with-karpenter/cloudformation.yaml"

# Statement names: official vs mine ([A-Za-z0-9]: "EC2" has a digit; the official file uses "Sid": "..." in JSON)
diff <(grep -oE '"?Sid"?: *"?[A-Za-z0-9]+' /tmp/karpenter-cfn.yaml | grep -oE '[A-Za-z0-9]+$' | sort -u) \
     <(grep -ohE 'sid += "[A-Za-z0-9]+"' modules/karpenter/controller.tf modules/karpenter/interruption.tf \
         | grep -oE '"[A-Za-z0-9]+"' | tr -d '"' | sort -u)

# Which statement is in which official policy
awk '/^  [A-Za-z]+Policy:$/ {p=$1} /"Sid":/ {gsub(/[",]/, "", $2); print p, $2}' /tmp/karpenter-cfn.yaml

# The content of one official statement
grep -n -A14 '"Sid": "<name>"' /tmp/karpenter-cfn.yaml
```

Remaining, harmless differences: `DenyHTTP` (official) = my `DenyInsecureTransport`; my `AllowEventBridgeToSend`
has no `Sid` in the official template.

**`helm.tf`:**

- **OCI registry** (`oci://public.ecr.aws/karpenter`): the chart is stored like a container image, no `helm repo add`.
- `controller.env AWS_REGION` and `nodeSelector node-role=system`: the same IMDS lesson as the LB Controller,
  and Karpenter must not run on nodes it launches itself.
- The Karpenter chart installs the **CRDs** (NodePool, EC2NodeClass). Our objects come from a local chart **after** it.

### Why a local Helm chart for CRD objects

| Option                                            | Problem / benefit                                                                                                      |
| ------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------- |
| `kubernetes_manifest`                             | Checks the CRD already during **plan**, but the CRD is installed in the same apply → first plan fails                  |
| `kubectl_manifest` (community `kubectl` provider) | Works, but an extra, non-HashiCorp provider                                                                            |
| **Local Helm chart** (chosen)                     | `helm_release` does not check CRDs at plan time; values come from tfvars; testable without a cluster (`helm template`) |

Used twice: `karpenter-nodes` (EC2NodeClass + NodePool) and `platform-gateway` (EnvoyProxy, GatewayClass, Gateway).

### EC2NodeClass and NodePool

| Object         | Question                          | Here                                                                                                                                                       |
| -------------- | --------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `EC2NodeClass` | **How** does a node look in AWS?  | Bottlerocket alias, the Karpenter node role (by name), subnets + SG by discovery tag, IMDSv2 + hop limit 1, gp3 encrypted volumes (xvda 4Gi OS, xvdb data) |
| `NodePool`     | **Which** nodes and **how many**? | amd64, spot + on-demand, categories c/m/t, generation > 4, `expireAfter 720h`, **limits** 16 vCPU / 64 GiB, consolidation                                  |

- **`limits` is a cost ceiling for the whole pool:** a broken Deployment cannot launch unlimited EC2; extra pods stay Pending.
- **Consolidation** (`WhenEmptyOrUnderutilized`): empty or underused nodes are removed, pods packed onto fewer nodes.
- **`expireAfter: 720h`:** every node is replaced after 30 days: fresh AMIs without manual work.
- **Label `node-role=apps`** on Karpenter nodes vs `node-role=system` on the managed node group.
- The `ami_alias` validation allows **only Bottlerocket**: the block device mappings assume its two volumes.
  `bottlerocket@latest` follows new releases; production would pin a version.
- **Destroy:** deleting the NodePool does not wait until Karpenter has terminated its instances.
  `teardown.sh` runs `kubectl delete nodepools --all` and waits for the nodes to disappear **before** `terraform destroy`.

### Helm templates are not YAML

- `{{ ... }}` is Go template syntax, rendered by Helm **before** the file becomes YAML.
- **A YAML formatter breaks it:** Prettier turned `{{ required ... }}` into `{ { required ... } }` and even split lines,
  so Helm saw a YAML map instead of a template (`invalid map key`). Fix: `.prettierignore` in the repo root:
  `**/charts/*/templates/`. Safest: write templates with a heredoc from the terminal (`cat > file <<'EOF'`).
- **Red underlines in VS Code are cosmetic:** the YAML extension cannot read templates. The Microsoft Kubernetes
  extension gives them a "helm" language mode. **The source of truth is `helm lint` and `helm template`**,
  like `terraform validate` for Terraform, not the editor's colors.
- `required "message" .Values.x` = the Helm version of "no defaults": a missing value fails with my message.
  Other helpers: `| quote` (as string), `toJson` (a list as `["a","b"]`), `printf`, `.Release.Namespace`.

### Default gp3 StorageClass

_Live test 1:_ this was the plan, but `storage.tf` stayed empty until the live test found it (PR #11). See
"Live test 1", problem 2.

- The EBS CSI driver creates no StorageClass. A PVC without `storageClassName` gets the **default** one.
- `WaitForFirstConsumer`: an EBS volume lives in ONE AZ; it is created only when the pod is scheduled, in that pod's AZ.
- `reclaim_policy = "Delete"` (chosen for the template / test): deleting the PVC deletes the volume, nothing orphaned.
  _Alternative:_ `Retain` for production databases, so an accidental PVC deletion does not delete the data.
- StorageClass parameters are always **strings** (`encrypted = "true"`).

### Gateway API with Envoy Gateway

**Decision:** Envoy Gateway behind an NLB. _Alternative:_ the LB Controller's own Gateway API support (ALB):
fewer components, but a newer feature and tied to AWS. Envoy Gateway (CNCF) shows that **not every controller needs
an IAM role**: it only gets RBAC, and the LB Controller does the AWS work (md 13.5).

```text
internet → NLB (created by the LB Controller) → Envoy proxy pods (namespace envoy-gateway-system)
         → HTTPRoutes in project namespaces (only with label gateway-access=true) → app Services
```

_Corrected after live test 1:_ the first version said the proxy runs in `gateway`. Only the `Gateway` object is
there; Envoy Gateway runs the proxy (Deployment + LoadBalancer Service) in its own namespace, `envoy-gateway-system`.

| Object         | Owner                     | Says                                                                                    |
| -------------- | ------------------------- | --------------------------------------------------------------------------------------- |
| `EnvoyProxy`   | platform                  | the proxy Service gets NLB annotations: `type external`, `nlb-target-type ip`, `scheme` |
| `GatewayClass` | platform                  | Gateways of class `envoy` are implemented by Envoy Gateway                              |
| `Gateway`      | platform                  | entry point: listener HTTP:80, `allowedRoutes` from labelled namespaces                 |
| `HTTPRoute`    | developers (project repo) | which host / path goes to which Service                                                 |

- **`nlb-target-type: ip`:** traffic goes straight to pod IPs (VPC CNI, md 8.1); `internet-facing` → public
  subnets with the `kubernetes.io/role/elb` tag from phase 1. Phase 1 and phase 5 meet here.
- **`allowedRoutes: from: Selector`**, not `All`: a random namespace cannot attach routes to the public entry point
  and hijack paths. Permissions also live **in the Gateway API objects**, not only in RBAC (md 13.6).
  After apply: `kubectl label namespace <ns> gateway-access=true`.
- **HTTP only in the template;** HTTPS (a certificate for the project's domain) is added in the project repo.
- **`depends_on = [module.lb_controller]`** (a dependency on a whole module): on destroy Envoy Gateway goes first,
  so the LB Controller can still delete the NLB; otherwise the NLB is orphaned and keeps costing money.
- `helm show crds <chart>` prints a chart's CRDs: a way to check that a field exists in that version, without a cluster.

### Chart versions: with or without "v"

| Chart                        | Version format     | Source                                              |
| ---------------------------- | ------------------ | --------------------------------------------------- |
| aws-load-balancer-controller | `3.7.1`            | `helm search repo eks/aws-load-balancer-controller` |
| karpenter                    | `1.15.4` (no v)    | `gh release view --repo aws/karpenter-provider-aws` |
| gateway-helm (Envoy)         | `v1.10.1` (with v) | `gh release view --repo envoyproxy/gateway`         |

Every project tags its charts its own way; a wrong `v` is a "chart not found" error at apply time.

### Useful commands (phase 5)

```bash
# Chart versions and contents (no cluster needed)
helm repo add eks https://aws.github.io/eks-charts && helm search repo eks/aws-load-balancer-controller
helm show chart  oci://public.ecr.aws/karpenter/karpenter --version 1.15.4
helm show values oci://public.ecr.aws/karpenter/karpenter --version 1.15.4   # every configurable value
helm show crds   oci://docker.io/envoyproxy/gateway-helm --version v1.10.1   # the CRD schemas

# Save chart versions into shell variables
LBC_APP_VERSION=$(helm search repo eks/aws-load-balancer-controller -o json | jq -r '.[0].app_version')

# Test a local chart without a cluster (a test values file in /tmp, not in the repo)
helm lint     modules/karpenter/charts/karpenter-nodes -f /tmp/karpenter-nodes-test-values.yaml
helm template karpenter-nodes modules/karpenter/charts/karpenter-nodes -f /tmp/karpenter-nodes-test-values.yaml
helm template platform-gateway charts/platform-gateway -f /tmp/platform-gateway-test-values.yaml --namespace gateway

# Create several files at once (bash brace expansion)
touch modules/karpenter/{versions,variables,node,interruption,controller,helm,outputs}.tf

# Did a formatter break a Helm template?
grep -n '{ {' charts/*/templates/*.yaml modules/*/charts/*/templates/*.yaml
```

---

## Restructure: every Terraform root under `terraform/`

### What changed and why

```text
before                             after
─────────────────────────────      ─────────────────────────────
infra/                             terraform/
├── bootstrap/   (a root!)         ├── bootstrap/        root
├── modules/                       ├── infra/            root
└── *.tf                           │   └── modules/      network, eks, ecr, github-oidc
platform/                          └── platform/         root
├── modules/                           ├── modules/      lb-controller, karpenter
├── charts/                            └── charts/       platform-gateway
└── *.tf                           apps/  k8s/  docs/  .github/
apps/  k8s/  docs/  .github/
```

- **The bootstrap was in the wrong place.** `infra/bootstrap/` looked like a part of `infra/`, but it is a fully
  independent root with its own (local) state, and the base of BOTH other roots. Siblings, not parent and child.
- **A cleaner repo root.** In a monorepo with `apps/`, `k8s/`, `docs/` and `.github/`, one `terraform/` folder shows at
  a glance: "the infrastructure code is here, everything else is something else".
- **Modules stay under their own root** (`terraform/infra/modules`, `terraform/platform/modules`).
  _Alternative:_ one shared `terraform/modules/`. That is worth it when several roots call the same module;
  each of my modules is used by exactly one root.
- **Done before the first apply on purpose:** no remote state yet and no CI workflows. Later, with a live state and
  pipelines, a move like this costs much more.
- **The backend `key`s did NOT change** (`infra/terraform.tfstate`, `platform/terraform.tfstate`): they are paths
  **inside the state bucket**, not folders in the repo.
- Commands in the older sections of these notes are relative to the root folder they were run in
  (e.g. `charts/...` in phase 5 means `terraform/platform/charts/...`).

### How the move was done (and the traps)

```bash
mkdir terraform
mv infra/bootstrap terraform/bootstrap      # first: it was inside infra/
mv infra terraform/infra
mv platform terraform/platform
```

- **`mv`, not `git mv`:** `git mv` only moves files that Git tracks. The git-ignored files (`terraform.tfvars`,
  `backend.hcl`, `backend_override.tf`, `.terraform/`) would have stayed in the old folders.
- **Path fixes in comments, with a safe pattern:**

  ```bash
  find terraform -type f \( -name '*.tf' -o -name '*.example' -o -name '*.yaml' \) -not -path '*/.terraform/*' -print0 \
    | xargs -0 perl -pi -e 's#(?<![\w./"-])infra/bootstrap#terraform/bootstrap#g; s#(?<![\w./"-])infra/#terraform/infra/#g; s#(?<![\w./"-])platform/#terraform/platform/#g'
  ```

  The lookbehind `(?<![\w./"-])` replaces a path only if no letter, dot, slash, quote or hyphen stands before it.
  It protected the backend keys (`"infra/terraform.tfstate"`) and the relative module sources (`./modules/...`).

- **`git diff` showed nothing after the move:** Git saw the old files as deleted and the new ones as untracked,
  and `git diff` only compares tracked files. After `git add -A`, the renames become visible:

  ```bash
  git diff --cached -M --stat                       # -M: detect renames (similar content = same file)
  git diff --cached -M | grep -E '^[-+][^-+]'       # only the real line changes
  ```

- **Rename detection is a guess by content:** the commit listed `infra/.terraform.lock.hcl → terraform/bootstrap/...`
  and `infra/bootstrap/.terraform.lock.hcl → terraform/infra/...`. The two lock files were identical, so Git paired
  them "wrong". Harmless: the files themselves are in the right place.
- **Check every root after the move**, in a subshell so `cd` does not leak into the next round:

  ```bash
  for d in bootstrap infra platform; do
    echo "== terraform/$d"
    (cd terraform/$d && terraform init -input=false > /dev/null && terraform validate)
  done
  ```

### `terraform/platform/charts/` vs `k8s/` vs `apps/`

|                 | Platform charts (`terraform/platform/charts`, `.../modules/*/charts`) | `k8s/`                                                                  | `apps/`                               |
| --------------- | --------------------------------------------------------------------- | ----------------------------------------------------------------------- | ------------------------------------- |
| Content         | **platform** objects: NodePool, EC2NodeClass, GatewayClass, Gateway   | **the app's** Kubernetes objects: Deployment, Service, HTTPRoute, PVC … | the app's source code and Dockerfiles |
| Installed by    | **Terraform** (`helm_release`)                                        | the app's CI/CD (project repo)                                          | built by the app's CI                 |
| Owner (md 13.6) | the platform team                                                     | the developers                                                          | the developers                        |
| In the template | ready                                                                 | only `.gitkeep`                                                         | only `.gitkeep`                       |

The template prepares **no specific stack**: the first project (and its stack) is decided after the template is
finished. `k8s/` and `apps/` are empty placeholders, so a new repo shows from day one where its own code goes.
A **PVC** (PersistentVolumeClaim) is how a pod asks for persistent storage; without a `storageClassName` it gets the
default `gp3` StorageClass of the platform.

## Refactor: shared `pod-identity-role` module

### The plan: one module for every Pod Identity role

The same five parts were written three times: in the LB controller module, in the Karpenter module and for the
EKS add-ons in `infra`. A fourth copy would have come with the first app.

| Part                                                                           | LB controller     | Karpenter | EKS add-ons (infra)                                   |
| ------------------------------------------------------------------------------ | ----------------- | --------- | ----------------------------------------------------- |
| trust document (`pods.eks.amazonaws.com`, `sts:AssumeRole` + `sts:TagSession`) | ✓                 | ✓         | ✓                                                     |
| IAM role                                                                       | ✓                 | ✓         | ✓ (`for_each` over the add-ons)                       |
| customer managed policies                                                      | 1 (official JSON) | 6         | –                                                     |
| AWS managed policies                                                           | –                 | –         | 1 per add-on                                          |
| Pod Identity association                                                       | ✓                 | ✓         | – (the add-on's own `pod_identity_association` block) |

After the refactor:

```text
terraform/modules/pod-identity-role/      trust + role + policies + attachments + association
   ▲               ▲                 ▲
   │               │                 └── infra/modules/eks/pod_identity.tf    module "addon_role" (for_each)
   │               └──────────────────── platform/modules/karpenter/controller.tf  module "controller_role"
   └──────────────────────────────────── platform/modules/lb-controller/main.tf    module "role"
   (later: terraform/app/ for the pods of the project)
```

### Decisions

| Decision                                                  | Chosen                                                                                               | Alternatives and why not                                                                                                                                                                                                           |
| --------------------------------------------------------- | ---------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Extract a module at all?                                  | **Yes**: 3 uses now, a 4th with the apps (rule of three); it holds real knowledge (the trust policy) | Keep the copies: a change to the trust (e.g. an extra condition) would be needed in 3+ places                                                                                                                                      |
| Own module or community module                            | **Own** (learning project)                                                                           | `terraform-aws-modules/eks-pod-identity` does the same; good sign that this is a real unit                                                                                                                                         |
| Where                                                     | **`terraform/modules/`**: shared by two roots (infra, platform, later app)                           | Inside one root's `modules/`: the other root would reach into a sibling root's folder                                                                                                                                              |
| Nesting                                                   | **One level**: root → component module → `pod-identity-role`                                         | Flat composition (root calls both and wires `role_arn`): HashiCorp's general advice, but a component would be split in two places, and Karpenter's policies are built inside its module. Deep nesting (3+ levels) is what to avoid |
| One role per call                                         | **Yes**; the caller repeats with module-level `for_each` (add-ons)                                   | A `map(object)` of roles inside the module: two levels of keys, needs `flatten` for the attachments; more complex for the same result                                                                                              |
| EKS add-ons too?                                          | **Yes**, with `association = null`                                                                   | Leave them out: then a 3rd trust copy stays. Two small inputs were enough to cover them                                                                                                                                            |
| Empty placeholder modules (`security`, `iam`, `database`) | **No**: only working code in the template; README "Where to add things" instead                      | Empty modules are dead code, they promise something that does not exist and fix a split before we know the content                                                                                                                 |

### The module's inputs

| Input                             | Type                                                           | LB controller              | Karpenter | Add-on          | App (later)        |
| --------------------------------- | -------------------------------------------------------------- | -------------------------- | --------- | --------------- | ------------------ |
| `name`                            | `string` (1-64 chars)                                          | ✓                          | ✓         | ✓               | ✓                  |
| `permissions.policies`            | `optional(map(string), {})`                                    | `{ official = file(...) }` | 6 entries | –               | what the app needs |
| `permissions.managed_policy_arns` | `optional(set(string), [])`                                    | –                          | –         | AWS managed ARN | usually –          |
| `association`                     | `object({cluster_name, namespace, service_account})` or `null` | object                     | object    | `null`          | object             |

- **`association`: one nullable object instead of four inputs.** First idea: a `create_association` bool next to
  `cluster_name`, `namespace`, `service_account`. These belong together, so they became one object: `null` means
  "no association", and a half-filled association is a type error. Same idea as a `user` prop that is `null` when
  nobody is logged in, instead of a separate `isLoggedIn` flag.
- **`permissions`: one object, at least one of the two lists non-empty.** Both kinds can be needed together (an app
  with its own S3 policy plus `CloudWatchAgentServerPolicy`), so the rule is "at least one" (a validation), not
  "exactly one". Alternatives were a `precondition` on the role or a validation that refers to another variable
  (Terraform 1.9+); one object keeps the rule in one place.
- **`managed_policy_arns` is a `set`**: a policy can be attached once; duplicates disappear silently (harmless here),
  and a set goes straight into `for_each`. The set's values are its keys, so removing one ARN does not shift others.
  ARNs are static strings, known at plan time. The ARN of a policy created in the same apply would not be: that
  is what `policies` is for.
- **`policies` is a map**: `for_each` needs the keys at plan time; the JSON values (with ARNs) may be unknown.
- **Two attachment resources** (`custom` over the created policies, `managed` over the set): merging them would put
  unknown ARNs into `for_each` keys.
- **Association with `count`, not `for_each`**: 0 or 1, decided by one condition; nothing can shift.
- **Policy descriptions are generic** (`Pod Identity role <name>: <key>`): the LB controller lost "matches chart
  x.y.z". A `map(object({json, description}))` would keep it, but every call would get longer.

### The "no defaults" rule, made more precise

> Root variables: no defaults (environment-specific values all come from tfvars). Module inputs: no defaults either,
> except `optional()` object attributes whose default is the neutral "nothing extra" value (empty map or set).

The rule exists so that environment-specific values never hide in code. "No extra permission" is not hidden
configuration, it is the neutral value. Big community modules work the same way.

### Which type for what

Choose the type by what the data **is**; whether it can be used in `for_each` follows from that.

| Question about the data                                                    | Type          | Example                                                              |
| -------------------------------------------------------------------------- | ------------- | -------------------------------------------------------------------- |
| One thing, with fixed named fields (types may differ)?                     | `object`      | `association`, `permissions`                                         |
| Many things of the same kind, the caller decides how many and their names? | `map(...)`    | `policies` (name => JSON)                                            |
| Many things, each a small record?                                          | `map(object)` | `addon_pod_roles` (name => { service_account, managed_policy_arns }) |
| Many simple values, no names, no repeats?                                  | `set(string)` | `managed_policy_arns`                                                |

An `object` is a record: you read its fields by name, you cannot `for_each` over it. A `map` is a collection.
Do not make something a `map(object)` "in case I want to loop later": if more copies are needed, a
module-level `for_each` on the caller side usually solves it without changing the variable.

### Module names vs folder names

```hcl
module "role" {                                  # the CALLER names the call: module.role
  source = "../../../modules/pod-identity-role"  # the folder: only the code
}
# module.role.role_arn = output "role_arn" of the call named "role"
```

Like `import Card from './fancy-card'`: the importer picks the name. The same folder can be called several times
under different names. `terraform init` lists the calls: `- karpenter.controller_role in ../modules/pod-identity-role`
(the path there is relative to the root, not to the calling module).

### A hidden bug the refactor found

The add-ons got their role with `role_arn = aws_iam_role.addon[...].arn`. That reference waits only for the
**role**, not for the policy **attachment**. The VPC CNI could start before `AmazonEKS_CNI_Policy` was attached:
pods without rights, nodes stuck `NotReady` until a restart (md 9.7). The LB controller and Karpenter already had
a `depends_on` for this, the add-ons did not. Fix: `depends_on = [module.addon_role]` on both add-on groups.
Seeing the three uses side by side made the missing protection visible.

`depends_on` on a whole module waits for every resource in it. For a big module that means a slower apply and more
`known after apply` values in the plan; here the module is small and every part is needed before the pods start.

### Addresses and names changed (no state yet, so nothing to migrate)

| Old                                                             | New                                                                              |
| --------------------------------------------------------------- | -------------------------------------------------------------------------------- |
| `module.lb_controller.aws_iam_role.this`                        | `module.lb_controller.module.role.aws_iam_role.this`                             |
| `module.karpenter[0].aws_iam_policy.controller["interruption"]` | `module.karpenter[0].module.controller_role.aws_iam_policy.this["interruption"]` |
| `module.eks.aws_iam_role.addon["vpc-cni"]`                      | `module.eks.module.addon_role["vpc-cni"].aws_iam_role.this`                      |

Policy names: `<cluster>-aws-lbc` → `<cluster>-aws-lbc-official`, `<cluster>-karpenter-<key>` →
`<cluster>-karpenter-controller-<key>`. Role names did not change.

With a live state, Terraform would see the old addresses as "destroy" and the new ones as "create". A `moved`
block only rewrites the address in the state:

```hcl
moved {
  from = aws_iam_role.controller
  to   = module.controller_role.aws_iam_role.this
}
```

A **renamed** resource is still replaced (`moved` cannot help there). This is why the refactor was done now.

Proof that nothing was lost or duplicated: the infra plan is still `56 to add`. The two add-on trust documents
have the same data source `id`: their JSON is identical.

### Project resources go to their own root

README "Where to add things": the project's own resources (database, buckets, queues, app roles) go to a new root,
e.g. `terraform/app/` with its own state key.

| Option                  | Pros                                                                                                         | Cons                                                                      |
| ----------------------- | ------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------- |
| **Own root**            | platform roots untouched; the app part can be destroyed alone; an app error does not block the platform plan | one more root and state                                                   |
| In `infra` / `platform` | fewer roots                                                                                                  | platform and project mixed; every app change runs the whole platform plan |

### Useful commands (refactor)

```bash
# validate a module on its own (a module needs no lock file of its own: delete it afterwards)
cd terraform/modules/pod-identity-role
terraform init -backend=false && terraform validate && terraform fmt -check -diff
rm -rf .terraform .terraform.lock.hcl
cd -

# after adding a new module call: init again (modules are installed at init)
terraform init && terraform validate

# no references left to the old addresses
grep -rnE 'aws_iam_role\.addon|pod_identity_assume_role' terraform/infra/modules/eks/

# the same number of resources as before, and the new addresses
terraform plan -no-color | grep -E '^Plan:|module\.eks\.module\.addon_role'
```

## Refactor (part 2): shared `node-role` module

### The plan: one module for every node role

After `pod-identity-role`, the whole `terraform/` folder was checked for more repeated code. One real candidate:
the node role, almost letter for letter the same in two places.

| Part                                          | `infra/modules/eks/iam.tf` (system node group)      | `platform/modules/karpenter/node.tf` |
| --------------------------------------------- | --------------------------------------------------- | ------------------------------------ |
| trust (`ec2.amazonaws.com`, `sts:AssumeRole`) | ✓                                                   | ✓                                    |
| IAM role                                      | `<cluster>-node`                                    | `<cluster>-karpenter-node`           |
| base policies `worker`, `ecr_pull`, `ssm`     | ✓                                                   | ✓ the same 3 ARNs                    |
| NO `AmazonEKS_CNI_Policy` (md 9.6)            | ✓                                                   | ✓                                    |
| `EC2_LINUX` access entry                      | – (EKS creates it for a managed node group, md 8.3) | ✓                                    |

Only two uses, so the rule of three is not met yet. Extracted anyway, because:

- The point is not the number of lines but that the **policy list must stay in sync**. A change for nodes (a new
  policy, or someone "fixing" a problem by adding the CNI policy) would be needed in two places.
- A project often adds a third node group (GPU, ARM, Windows): same role, maybe one extra policy.
- No state yet: the refactor is free now.

```text
terraform/modules/node-role/      trust + role + base policies + extra policies + optional EC2_LINUX entry
   ▲                  ▲
   │                  └── platform/modules/karpenter/node.tf   module "node_role"  (access_entry = { cluster_name })
   └───────────────────── infra/modules/eks/iam.tf             module "node_role"  (access_entry = null)
```

### The module's inputs

| Input               | Type                                 | System node group | Karpenter                  |
| ------------------- | ------------------------------------ | ----------------- | -------------------------- |
| `name`              | `string` (1-64 chars)                | `<cluster>-node`  | `<cluster>-karpenter-node` |
| `extra_policy_arns` | `set(string)`, no default            | `[]`              | `[]`                       |
| `access_entry`      | `object({ cluster_name })` or `null` | `null`            | `{ cluster_name = ... }`   |

- **The 3 base policies are fixed in the module, not an input.** That list is the module's knowledge: every node
  role gets exactly these.
- **A validation forbids `AmazonEKS_CNI_Policy` in `extra_policy_arns`** (md 9.6): the VPC CNI has its own
  Pod Identity role; on the node role every pod could reach it if the IMDS hop limit ever changed (md 8.4).
- **`extra_policy_arns` has no default**, callers write `[]`: the refined rule allows `optional()` defaults only on
  object attributes, and this is a single, standalone set.
- **`access_entry` is a nullable object with one field.** A nullable string would be enough today. The object keeps
  the same pattern as `association` in `pod-identity-role`, and a new field later does not change the calls.

### Callers wait for the whole module

The managed node group and the Karpenter `nodes` release get the role through `role_arn` / `role_name`. That
reference waits only for the **role**, not for its policy attachments (or the access entry). So both use
`depends_on = [module.node_role]`: on create the policies are attached before the first node starts, on destroy
they stay until the nodes are gone. The Karpenter `nodes` release waited only for the access entry before; now it
waits for the policies too.

### Proof

The infra plan is still `56 to add`; the node role is at its new address:

```text
module.eks.module.node_role.aws_iam_role.this
module.eks.module.node_role.aws_iam_role_policy_attachment.base["ecr_pull"]
module.eks.module.node_role.aws_iam_role_policy_attachment.base["ssm"]
module.eks.module.node_role.aws_iam_role_policy_attachment.base["worker"]
```

The node trust document has a different data source `id` than the Pod Identity trust (different JSON: EC2, not pods).

### Checked, but not extracted

| Repetition                                                  | Where                           | Why not                                                                                     |
| ----------------------------------------------------------- | ------------------------------- | ------------------------------------------------------------------------------------------- |
| Cluster role (`eks.amazonaws.com` trust)                    | 1 place                         | nothing to share                                                                            |
| GitHub OIDC roles                                           | 1 module, `for_each`            | already in one place                                                                        |
| Karpenter SQS + EventBridge                                 | 1 place                         | only Karpenter needs it                                                                     |
| Local Helm chart pattern                                    | 2 charts with different content | only the form is the same                                                                   |
| `aws_caller_identity`                                       | 2 places, 1 line each           | a module would be bigger than what it replaces                                              |
| `versions.tf` / backend block                               | every root                      | no variables in a backend block: cannot be shared                                           |
| State bucket security (PAB, SSE, versioning, TLS-only Deny) | 1 place (bootstrap)             | **later candidate**: a `secure-bucket` module when an app root needs S3 buckets, not before |

### `modules/` folders: the name is the kind, the place is the scope

Under `terraform/` there are two kinds of folders side by side: **roots** (`bootstrap`, `infra`, `platform`: they
are applied) and **building blocks** (`modules`: never applied directly).

| Place                         | Who may use it         |
| ----------------------------- | ---------------------- |
| `terraform/infra/modules/`    | only the infra root    |
| `terraform/platform/modules/` | only the platform root |
| `terraform/modules/`          | every root (shared)    |

| Layout                                                                     | Where it is common                                  | Why not (for now)                                                                                    |
| -------------------------------------------------------------------------- | --------------------------------------------------- | ---------------------------------------------------------------------------------------------------- |
| **Roots + `modules/` side by side** (chosen)                               | HashiCorp examples, many monorepos                  | – : `modules` is the name everyone looks for                                                         |
| Roots in their own parent folder: `live/`, `stacks/`, `envs/` + `modules/` | Terragrunt (`live/` + `modules/`), bigger companies | worth it with many roots or several environments (dev, prod): a project decision, not the template's |
| `common-modules`, `shared-modules`, `lib`                                  | less common                                         | the place already says "shared"; not a standard name                                                 |

### Useful commands (node-role)

```bash
# the same checks as for pod-identity-role
cd terraform/modules/node-role
terraform init -backend=false && terraform validate && terraform fmt -check -diff
rm -rf .terraform .terraform.lock.hcl
cd -

# no references left to the old node role addresses
grep -rnE 'aws_iam_role\.node|node_assume_role|aws_iam_role_policy_attachment\.node' terraform/infra/modules/eks/
grep -rnE 'aws_iam_role\.node|node_assume_role|aws_eks_access_entry\.node' terraform/platform/modules/karpenter/

# the same number of resources, the new addresses
(cd terraform/infra && terraform plan -no-color | grep -E '^Plan:|module\.eks\.module\.node_role')
```

## Phase 6: CI/CD with GitHub Actions

### The plan: every change goes through a pull request, CI checks it, an approved job applies it

No long-lived AWS keys anywhere: every job that needs AWS gets short-lived credentials through GitHub OIDC
(the three CI roles from phase 4, md 10.2). The repository is **public**, so its Actions logs are public too:
this shaped many decisions below.

### The big picture: what runs when

```text
1. PULL REQUEST to main (terraform-pr.yml)                                           AWS?
   ┌──────────────────────────┬───────────────────────────┬──────────────────────────┐
   │ terraform-checks         │ helm-charts               │ workflow-lint            │ no
   │  fmt -check (cheapest)   │  helm lint + template     │  actionlint (syntax)     │
   │  init -backend=false     │  with ci/*-values.yaml    │  zizmor (security)       │
   │  validate (3 roots)      │                           │                          │
   └────────────┬─────────────┴───────────────────────────┴──────────────────────────┘
                │ needs: (only if the code is valid)
                ▼
   terraform-plan  (only if CI_AWS_ENABLED, not a fork, not Dependabot)              read-only
     OIDC -> gha-plan role (sub = repo:<owner>/<repo>:pull_request)
     plan of terraform/infra -> file; job summary: counts + changed addresses (masked, sanitized)

   Ruleset: all 4 checks required (skipped = success), branch up to date, squash merge only
                │
                ▼ merge
2. PUSH to main, terraform/infra/** or terraform/modules/** changed (terraform-apply.yml)
   terraform-apply  environment: production -> WAITS for approval, only main may deploy   admin
     OIDC -> gha-apply role (sub = repo:<owner>/<repo>:environment:production)
     plan (after the approval, on the current main) -> apply tfplan (only if there are changes)

3. IMAGES: a project's caller workflow (push to main, apps/<app>/** changed)
   or a manual run from main  ->  ecr-push.yml (reusable)                                push only
     OIDC -> gha-ecr-push role (sub = repo:<owner>/<repo>:ref:refs/heads/main)
     docker build apps/<app> -> <project>/<app>:<git sha> (skipped if the tag exists)

4. DEPENDABOT (weekly, Monday 06:00 Budapest, 7-day cooldown)
     pull requests for GitHub Actions (SHA + version comment) and Terraform providers (lock files)
     -> the same pull request checks (plan skipped: run it locally before merging)
```

**Why this order:**

- **Fail fast, cheap first.** `fmt` takes seconds, `validate` needs provider downloads, `plan` needs AWS and the
  state. A typo stops the run before anything expensive or anything that touches AWS.
- **Independent checks run in parallel.** Terraform, Helm and workflow linting do not depend on each other: the
  total time is the slowest job, not the sum.
- **`needs:` only where there is a real dependency.** The plan only makes sense for valid code.
- **Apply after merge, with a human gate.** Review happens on the pull request (code + plan summary); the apply
  waits for an approval, and only `main` can reach the environment.

### What runs where

| Root                  | Plan                                                  | Apply                          | Why                                                                                |
| --------------------- | ----------------------------------------------------- | ------------------------------ | ---------------------------------------------------------------------------------- |
| `terraform/bootstrap` | local                                                 | local                          | creates the state bucket; local state; changes almost never                        |
| `terraform/infra`     | CI (pull request, gha-plan)                           | CI (main, gha-apply, approval) | AWS APIs only; the FIRST apply is local, because it creates the CI roles (md 10.2) |
| `terraform/platform`  | CI validates only (fmt, validate, helm lint/template) | local                          | it needs the Kubernetes API, which accepts only our IP (decision 1)                |

### The OIDC `sub` decides which role a job can get

The trust policy of each role checks the `sub` claim of the GitHub token (phase 4). The `sub` depends on HOW the
job runs, so every workflow must match its role exactly:

| Job             | Must                                                   | `sub`                                        | If it is wrong                                |
| --------------- | ------------------------------------------------------ | -------------------------------------------- | --------------------------------------------- |
| terraform-plan  | `on: pull_request`, NO `environment:`                  | `repo:<owner>/<repo>:pull_request`           | an environment changes the sub -> AWS refuses |
| terraform-apply | `environment: production`                              | `repo:<owner>/<repo>:environment:production` | without it: `ref:refs/heads/main` -> refused  |
| ecr-push        | push to main or a manual run from main, NO environment | `repo:<owner>/<repo>:ref:refs/heads/main`    | another branch -> refused                     |

_Live test 1:_ with GitHub's immutable subject (the default for new repos) the prefix is
`repo:<owner>@<owner id>/<repo>@<repo id>`, not `repo:<owner>/<repo>`. The trust policies now take it from
`github_oidc_subject_prefix`. See "Live test 1", problem 1.

**The real lock on the admin role is the environment's settings, not only the trust policy.** Any branch could
write a workflow with `environment: production`. What stops it: deployment branches = `main` only, a required
reviewer, and no admin bypass (`scripts/github-setup.sh`).

### Decisions

**1. The platform root and the locked EKS endpoint**

The EKS public endpoint accepts only our IP (`public_access_cidrs`). A GitHub-hosted runner has a random IP.

| Option                                                               | Pros                                           | Cons                                                                                    |
| -------------------------------------------------------------------- | ---------------------------------------------- | --------------------------------------------------------------------------------------- |
| **A. Platform applied locally; CI only validates it** (chosen)       | endpoint stays locked; simple; least privilege | platform changes are not applied by CI                                                  |
| B. Open the endpoint (`0.0.0.0/0`)                                   | CI can do everything                           | the API is reachable from anywhere (auth still required, but a bigger attack surface)   |
| C. The job adds its own IP to `public_access_cidrs`, then removes it | endpoint mostly locked                         | each cluster update takes minutes; a failed job leaves the IP in; complex               |
| D. Self-hosted runner in the VPC                                     | private endpoint possible                      | not allowed for a public repo (anyone's pull request could run code on it); costs money |

Consequence: the `gha-apply` role **lost its ClusterAdmin access entry** (`access.tf`): CI cannot reach the API
anyway, and a role should not have rights it does not use. The infra plan went from 56 to **54 to add**. To go to
B or C later: add the role back to `local.cluster_admins` with a fixed map key (md 7.6), as before.

**2. What may appear in a public log**

| Option                                                         | Why (not)                                                                                     |
| -------------------------------------------------------------- | --------------------------------------------------------------------------------------------- |
| Full plan in the log or as a pull request comment              | rejected: public and permanent                                                                |
| Plan file as an artifact                                       | rejected: it contains every value; artifacts of a public repo can be downloaded               |
| **Mask + sanitize + summary only** (chosen)                    | the full plan goes to a file; the job summary gets the `Plan:` line and the changed addresses |
| Encrypted artifact (e.g. `age`), only the reviewer can decrypt | the team-sized answer; too much for a solo repo                                               |

Masking details (`::add-mask::`):

- GitHub masks a secret only as the **exact whole string**. The IP inside `["1.2.3.4/32"]` or the e-mail inside an
  ARN would not be masked, so the job registers every IPv4 and e-mail address of the tfvars one by one.
- The **account ID** is masked twice: by `configure-aws-credentials` (`mask-aws-account-id`) and by hand from
  `aws sts get-caller-identity`. Belt and braces: the action is on a new major version, and the code shows it.
- **Resource addresses are sensitive too**: `aws_eks_access_entry.admin["arn:aws:iam::<account>:user/<e-mail>"]`.
  The summary goes through a `sanitize` function (sed) as a second layer.
- The full plan: run `terraform plan` locally.

**3. How CI gets `terraform.tfvars` (git-ignored)**

| Option                                                     | Why (not)                                                                                                                                |
| ---------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- |
| 18 separate `TF_VAR_*` secrets/variables                   | 18 values to keep in sync with the local file by hand                                                                                    |
| **The whole file in one secret** (`INFRA_TFVARS`) (chosen) | the same file as locally; update: `gh secret set INFRA_TFVARS < terraform/infra/terraform.tfvars`; parts are masked by hand (decision 2) |
| A committed `ci.tfvars`                                    | real values in a public repo: rejected                                                                                                   |

The state bucket name (contains the account ID) is a secret too, given at `init` with `-backend-config` (no
`backend.hcl` in CI). Region and project name are not sensitive: repository **variables**.

**4. What exactly is approved**

The environment pauses the job **before** it starts, so the approval comes before this job's plan.

| Option                                                                                 | Why (not)                                                                            |
| -------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------ |
| **Plan + apply in the approved job** (chosen); the reviewed plan is the pull request's | simple; "branch must be up to date" + the concurrency group keep the two plans close |
| Plan job -> plan file as artifact -> approved apply job                                | the exact plan is applied, but the plan file is sensitive (decision 2)               |

If the plan shows no changes (e.g. a re-run), the apply step is skipped.

**5. State lock for the read-only plan**

`use_lockfile = true` writes a `.tflock` object even during a plan. Solved in phase 4: the gha-plan role may
`PutObject`/`DeleteObject` only `*.tflock` in the state bucket. Plans and applies wait for each other
(`-lock-timeout=5m`).

**6. Fork and Dependabot pull requests**

| Pull request from | AWS plan job                                         | Why                                                                                            |
| ----------------- | ---------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| a fork            | skipped (`head.repo.full_name == github.repository`) | GitHub gives no OIDC token and no secrets to forks: good, it must stay so                      |
| Dependabot        | skipped (`github.actor != 'dependabot[bot]'`)        | its runs cannot read repository secrets; run the plan locally before merging a provider update |

A skipped required check counts as success, so these pull requests are not blocked. Never `pull_request_target`
with a checkout of the pull request's code: that would give untrusted code the repository's secrets.

**7. Repository secrets vs environment secrets** (zizmor `secrets-outside-env`)

| Job             | Secrets                                                                    | Why                                                                                                                                                                                                                                                                 |
| --------------- | -------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| terraform-plan  | repository secrets, `# zizmor: ignore[secrets-outside-env]` on the 3 lines | an environment would change the `sub` and the plan role would refuse. They are configuration (ARN, bucket, tfvars), not credentials: the AWS access is limited by the OIDC trust and the read-only role. Only the owner can write to the repo; forks get no secrets |
| terraform-apply | **environment secrets** of `production`                                    | here the stakes are real (admin role), and the `sub` is `environment:production` anyway                                                                                                                                                                             |
| ecr-push        | repository secret                                                          | same reason as the plan. zizmor did NOT flag it (a reusable workflow gets its secrets from the caller), so it has no ignore comment: an unneeded ignore would suggest a risk that zizmor does not see                                                               |

**8. The ECR push workflow**

| Decision           | Chosen                                                                                     | Alternatives                                                        |
| ------------------ | ------------------------------------------------------------------------------------------ | ------------------------------------------------------------------- |
| Shape              | reusable (`workflow_call`) + `workflow_dispatch`; a project adds a ~15 line caller per app | a full workflow per app: the same 40 lines copied                   |
| Tag                | the git commit SHA                                                                         | `latest`: ECR is IMMUTABLE, and a moving tag does not say what runs |
| Tag exists already | skip (`docker manifest inspect`, needs only `ecr:BatchGetImage`)                           | fail: a re-run of the same commit would be red                      |
| Input check        | regex `^[a-z0-9]([a-z0-9-]*[a-z0-9])?$` + the Dockerfile must exist, before checkout       | no check: `../` or `$( )` in a path or command (injection)          |
| ECR login          | AWS CLI (`get-login-password \| docker login`)                                             | `aws-actions/amazon-ecr-login`: one more dependency for the same    |

A caller workflow of a project:

```yaml
# .github/workflows/app-backend.yml
name: app-backend
on:
  push:
    branches: [main]
    paths: [apps/backend/**]
permissions: {}
jobs:
  image:
    permissions:
      contents: read
      id-token: write
    uses: ./.github/workflows/ecr-push.yml
    with:
      app: backend
    secrets: inherit
```

Trap for later: a pull request that only changes `k8s/backend/` builds no image. The manifest must point to the SHA
of the commit where `apps/backend/` last changed; the SHA of the k8s commit has no image -> `ImagePullBackOff`.
Real projects let CI (or a GitOps tool, e.g. Argo CD Image Updater) write the new tag into the manifest.

### Workflow security baseline (every workflow)

| Rule                                  | How                                                                       | Why                                                                                                    |
| ------------------------------------- | ------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------ |
| Least privilege token                 | `permissions: {}` at the top, each job lists only what it needs           | the default token can write to the repo                                                                |
| OIDC only where needed                | `id-token: write` on the AWS jobs only                                    | the token is the key to the role                                                                       |
| Pinned actions                        | `owner/action@<full commit SHA> # vX.Y.Z`, Dependabot updates both        | a tag can be moved to malicious code; a SHA cannot                                                     |
| No credentials left behind            | `actions/checkout` with `persist-credentials: false`                      | otherwise the token stays in `.git/config` for every later step                                        |
| No template injection                 | `${{ }}` values go through `env:`, never straight into `run:`             | an attacker-controlled string (branch name, PR title, input) could become shell code                   |
| Pinned runner                         | `ubuntu-24.04`, not `ubuntu-latest`                                       | `latest` switches by itself one day                                                                    |
| Timeouts                              | `timeout-minutes` on every job                                            | the default is 6 hours                                                                                 |
| Concurrency                           | pull requests: cancel the old run; apply: **never cancel**                | a cancelled apply can leave half-created resources and a stuck lock                                    |
| No `paths:` filter on required checks | pull request workflow runs on every PR                                    | a required check that never starts blocks the PR forever; the apply workflow may filter (not required) |
| Linters in CI and locally             | actionlint (syntax, expressions, shellcheck of `run:`), zizmor (security) | mistakes are found before they run                                                                     |

How to find the SHA of an action (an annotated tag has its own SHA, the commit SHA is needed):

```bash
a=actions/checkout
tag=$(gh release view -R "$a" --json tagName --jq .tagName)
gh api "repos/$a/commits/$tag" --jq .sha
```

### zizmor: personas, ignored and suppressed

| Persona                 | Shows                                                          |
| ----------------------- | -------------------------------------------------------------- |
| `regular` (default, CI) | real, reliable findings                                        |
| `pedantic`              | + style and "good practice" notes                              |
| `auditor`               | everything, also checks with many false positives (for audits) |

- **"N suppressed"**: findings hidden by the persona. `--persona=pedantic` did not show ours, `--persona=auditor` did.
  `--min-severity` / `--min-confidence` filter by level, they do not reveal persona-hidden findings.
- **"N ignored"**: findings accepted on purpose with `# zizmor: ignore[<audit>]` at the end of the line. Only that
  line, only that audit. The reason goes into a comment above.
- **Offline vs online**: without a token zizmor skips audits that need the GitHub API (e.g. does the SHA match the
  version comment). Locally: `GH_TOKEN=$(gh auth token) pipx run zizmor .github/workflows`.

### Helm charts in CI: test values

Our charts get every value from Terraform: `values.yaml` is empty on purpose, and the templates use `required`.
So `helm template` without values fails (it did, in the first CI run: locally we had used `--set`).

| Option                                                                        | Why (not)                                                                                      |
| ----------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| **`ci/*-values.yaml` in each chart** (chosen, the `chart-testing` convention) | test values next to the chart, versioned; several sets possible; `values.yaml` stays empty     |
| `--set` in the workflow                                                       | test values far from the chart; a new chart needs a workflow change                            |
| defaults in `values.yaml`                                                     | the `required` protection is lost: a missing Terraform value would silently install an example |

A `.helmignore` with `ci/` keeps the test values out of the installed chart. The workflow fails with a clear message
if a chart has no `ci/*-values.yaml`. `shopt -s nullglob`: an unmatched glob becomes an empty list, not the pattern.

### Dependabot

| Decision           | Chosen                                       | Why                                                                     |
| ------------------ | -------------------------------------------- | ----------------------------------------------------------------------- |
| Ecosystems         | `github-actions` + `terraform` (the 3 roots) | `docker` waits for the first Dockerfile (commented example in the file) |
| Grouping           | one pull request per ecosystem               | fewer CI runs; a broken update must be found inside the group           |
| Schedule           | weekly, Monday 06:00 Europe/Budapest         | daily is noise for a template; security updates come immediately anyway |
| `cooldown: 7 days` | only for version updates                     | a hijacked release is usually pulled within days                        |

| Dependabot feature | Turned on by                     | Opens a pull request?                           |
| ------------------ | -------------------------------- | ----------------------------------------------- |
| alerts             | repo setting (`github-setup.sh`) | no, a Security tab alert                        |
| security updates   | repo setting (`github-setup.sh`) | yes, immediately, ignores schedule and cooldown |
| version updates    | `.github/dependabot.yml`         | yes, by schedule and cooldown                   |

**Not updated by Dependabot, check by hand:** the Helm chart versions (in the git-ignored tfvars; `helm search repo`
/ `helm show chart`) and the actionlint Docker image digest (Docker Hub API, see "Useful commands").

### Repository settings as a script: `scripts/github-setup.sh`

Settings are **not copied** from a template. The old README listed manual `gh` commands, one of them "run only once"
(a second ruleset `POST` duplicates or fails).

| Option                                                   | Why (not)                                                                                                                                                                                              |
| -------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Manual commands in the README                            | copy-paste in every repo; not repeatable                                                                                                                                                               |
| **Idempotent bash script** (chosen)                      | one command; safe to run again (creates or updates); prints the result                                                                                                                                 |
| Terraform `github` provider (a `terraform/github/` root) | real IaC with drift detection, the usual choice for many repos in an organization; but it needs an admin GitHub token for Terraform (one more long-lived secret) and secrets would end up in the state |

What it sets: security features, read-only `GITHUB_TOKEN`, fork approval, ruleset `protect-main` (no deletion, no
force push, pull request with 0 approvals and squash only, 4 required checks from the GitHub Actions app
`integration_id: 15368`, branch up to date), environment `production` (reviewer, `prevent_self_review: false`,
`can_admins_bypass: false`, only `main`), variables `AWS_REGION` and `PROJECT_NAME` from the tfvars.

- `set -euo pipefail`: stop at the first error, unset variable or failing pipe: never half-configured.
- `integration_id` binds a required check to the GitHub Actions app: nothing else can paint a check with the same
  name green.
- 0 required approvals: in a solo repo you cannot approve your own pull request. Squash only: one commit per pull
  request on `main`.

Proven live: a second run said `updated` and `already there`; a merge commit was refused (`Merge commits are not
allowed`); a direct push to `main` was refused (`GH013: Repository rule violations: Changes must be made through a
pull request. 4 of 4 required status checks are expected.`).

### Traps of this phase

- **`gh pr checks` right after a push says "no checks reported"**: GitHub needs a few seconds to register the run.
  `sleep 15 && gh pr checks --watch`.
- **Helm `required` in CI**: see "test values" above.
- **Real values in a comment**: an explanation example in `access.tf` (phase 4) contained the real account ID and
  e-mail. Removed now; it stays in the git history. Account IDs are not secret by AWS's own rules, the e-mail is
  the IAM user name. Lesson: examples in a public repo use `123456789012` and `my-user`, always.
- **New major versions of actions** (checkout v7, setup-terraform v4, setup-helm v5, configure-aws-credentials v6):
  input names can change; actionlint checks them locally.

### Still open (closure)

- `scripts/github-ci-secrets.sh`, after the first local infra apply: repository secrets (plan, ecr-push),
  `production` environment secrets (apply), then `CI_AWS_ENABLED=true`.
- The first live test: a pull request -> plan summary -> merge -> approval -> apply ("No changes").
- Check whether Dependabot pull requests really get no OIDC token (the plan job is skipped for them anyway).

### Next steps (not in the template, a project decision)

- Image signing and provenance / SBOM (supply chain), a vulnerability scanner in CI (e.g. Trivy) on top of ECR scan on push.
- CD: CI writes the new image tag into the manifests, or a GitOps tool (Argo CD, Flux).
- Scheduled drift detection: a nightly plan that alerts when the real infrastructure differs from the code.
- More Terraform linters: tflint (provider-specific mistakes), checkov / trivy config (security misconfigurations).
- Encrypted plan artifacts for team review (decision 2).
- The Terraform `github` provider for repository settings when there are many repos.

### Checklist: what to think about in a CI/CD for infrastructure as code

**Identity and permissions**

- [ ] No long-lived keys: OIDC federation, one role per situation (plan, apply, push).
- [ ] Each role's trust: exact `aud` and `sub` (`StringEquals`), not a wildcard over the whole repo.
- [ ] Read-only role for pull requests; the only extra right is what the tool must write (the state lock).
- [ ] The apply role behind a human gate (environment: reviewer, branch restriction, no admin bypass).
- [ ] Every role gets only the rights it uses (e.g. no cluster access if CI does not reach the cluster).

**Secrets and public logs**

- [ ] What is secret, what is only configuration? Credentials never in the repo; configuration may be a secret
      just to keep it out of public logs.
- [ ] Logs, job summaries and artifacts of a public repo are public: mask parts, sanitize summaries, never
      upload the plan file.
- [ ] Example values in committed files: documentation values only (`123456789012`, `203.0.113.10`).

**State**

- [ ] Remote state with locking; who may read it, who may write it, who may only lock.
- [ ] One apply at a time (concurrency group, never cancel), lock timeout instead of an instant failure.
- [ ] The first apply and the CI roles: chicken and egg, so the first run is local.

**Safety of the change itself**

- [ ] Cheap checks first: fmt, validate, lint; plan only for valid code.
- [ ] A plan on every pull request; apply only after merge and approval.
- [ ] What is applied is what was reviewed (or close enough: branch up to date).
- [ ] Resources outside the state (e.g. Karpenter nodes, load balancers from Services) need their own cleanup.

**Supply chain**

- [ ] Actions pinned to commit SHAs, images to digests; who updates them (Dependabot, or by hand)?
- [ ] Cooldown for new versions; security updates immediately.
- [ ] Untrusted input never becomes code (template injection, fork pull requests, `pull_request_target`).

**Reliability and cost**

- [ ] Timeouts on every job; required checks must always start (no path filter on them).
- [ ] Re-runs are safe (idempotent steps, existing image tag = skip).
- [ ] What does a failed run leave behind, and how do you see it (summary with `if: always()`)?

**Repeatability**

- [ ] Repository settings as code or as an idempotent script, not as click-through instructions.
- [ ] The same tool versions locally and in CI (Terraform, Helm, linters).

### Useful commands (phase 6): GitHub from the terminal

```bash
# ---------- pull requests and checks ----------
gh pr create --base main --title "..." --body "..."
sleep 15 && gh pr checks --watch            # live status of every check of the current branch's PR
gh pr checks <number>
gh pr list                                  # open pull requests (Dependabot's too)
gh pr view <number> --web                   # only if you really want the browser
gh pr update-branch <number>                # bring the branch up to date with main (required by the ruleset)
gh pr merge <number> --squash --delete-branch

# ---------- workflow runs ----------
gh run list --limit 10                      # workflow, branch, event (push / pull_request / dynamic), result
gh run list --workflow terraform-apply.yml --limit 3
gh run list --workflow "Dependabot Updates" --limit 4
gh run watch <run-id>                       # follow a running run
gh run view <run-id> --log-failed           # only the logs of the failed steps
gh run rerun <run-id> --failed              # re-run only the failed jobs
gh workflow run terraform-apply.yml         # manual run (workflow_dispatch)
gh workflow run ecr-push.yml -f app=backend

# ---------- approvals of the production environment ----------
gh api "repos/<owner>/<repo>/actions/runs/<run-id>/pending_deployments"   # what waits for approval
# approve: in the run's page, or with the API (environment id from the call above):
gh api -X POST "repos/<owner>/<repo>/actions/runs/<run-id>/pending_deployments" \
  -F "environment_ids[]=<environment-id>" -f state=approved -f comment="reviewed"

# ---------- variables and secrets ----------
gh variable list
gh variable set CI_AWS_ENABLED --body true
gh secret list
gh secret list --env production
gh secret set INFRA_TFVARS < terraform/infra/terraform.tfvars              # value from a file (stdin)
gh secret set AWS_ROLE_APPLY_ARN --env production --body "<arn>"

# ---------- repository settings ----------
./scripts/github-setup.sh                   # idempotent: security, token, ruleset, environment, variables
gh api "repos/<owner>/<repo>/rulesets" --jq '.[] | {id, name, enforcement}'
gh api "repos/<owner>/<repo>/environments/production" --jq '{can_admins_bypass, deployment_branch_policy}'

# ---------- linters, locally ----------
actionlint
GH_TOKEN=$(gh auth token) pipx run zizmor .github/workflows
GH_TOKEN=$(gh auth token) pipx run zizmor --persona=auditor .github/workflows
shellcheck scripts/*.sh                     # sudo apt install shellcheck

# ---------- pins that Dependabot does not update ----------
curl -s "https://hub.docker.com/v2/repositories/rhysd/actionlint/tags/?page_size=5" \
  | jq -r '.results[] | "\(.name)  \(.digest)"'
```

## Lifecycle scripts and how the pieces fit together

### The plan: one command per step of the lifecycle

What has to be done in the same order every time, or in every new repo, is a script, not a list of manual steps.

```text
scripts/
├── lib/common.sh          shared helpers (log, fail, confirm, require_*, tfvar, tf, tf_apply, elapsed)
├── github-setup.sh        repository settings: once per repo, idempotent              (no AWS)
├── apply-all.sh           bootstrap -> infra -> (CI) -> platform, plan + approval per root
├── github-ci-secrets.sh   connect / disconnect GitHub Actions (after the first infra apply)
├── smoke-test.sh          does the platform work? 5 tests without any project
└── teardown.sh            everything down, including what is not in the Terraform state
```

```text
new repo ─► github-setup.sh ─► fill in the tfvars ─► apply-all.sh ──────────────────────► teardown.sh
                                                      │  bootstrap                            │ CI off
                                                      │  backend.hcl + override removed       │ namespaces, Karpenter
                                                      │  infra (~20 min)                      │ platform, infra
                                                      │  github-ci-secrets.sh (optional)      │ state bucket
                                                      │  platform                             │ override back
                                                      └► smoke-test.sh                        └► local mode again
```

### Decisions

| Decision                         | Chosen                                                                           | Alternatives and why not                                                                                  |
| -------------------------------- | -------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------- |
| Shared code                      | `scripts/lib/common.sh`, loaded with `source`                                    | the same helpers copied into 5 scripts (the same reason as the shared Terraform modules)                  |
| Strict mode                      | `set -euo pipefail` in `common.sh` (so in every script)                          | without it a failed command is silently ignored and the script goes on half-done                          |
| Approval in `apply-all.sh`       | per root: plan to a file → shown → `y/N` → apply exactly that plan               | `-auto-approve`: you would not see what is created; a plain Enter means NO                                |
| Approval in `teardown.sh`        | ONCE at the start: type the project name; then it runs alone                     | a question per step: you would have to sit next to a 20-minute run; one deliberate confirmation is enough |
| Re-runs                          | every script can be started again after a failure                                | Terraform skips what exists; the teardown checks cluster, bucket and state before each step               |
| `backend.hcl`                    | generated by `apply-all.sh` from the bootstrap output                            | copied by hand: it is derived data, a typo breaks the backend                                             |
| GitHub CI secrets at teardown    | deleted, `CI_AWS_ENABLED=false` (`github-ci-secrets.sh --disable`)               | kept: after a teardown they point to roles and a bucket that do not exist                                 |
| Karpenter test in the smoke test | on by default, `--skip-karpenter` to leave it out                                | off by default: Karpenter is a main part of the platform, untested it is unknown                          |
| Cost per hour                    | printed by `apply-all.sh` from checked current prices (TODO before the live run) | from memory: prices change                                                                                |

### The backend override lifecycle

The infra and platform roots have a `backend "s3"` block. Without a state bucket (before the first apply, after a
teardown) a plan needs a local backend: `backend_override.tf` (git-ignored), from the committed
`backend_override.tf.example`.

| Situation                                                 | Files                                                                                                  | What you can do                                                                                    |
| --------------------------------------------------------- | ------------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------- |
| **A. No remote state** (fresh clone, or after a teardown) | `.example`; the active override (teardown copies it back; in a fresh clone: `cp` once)                 | `validate` (no backend needed: `init -backend=false`), **plan** with the override. **Never apply** |
| **B. `apply-all.sh`**                                     | bootstrap creates the bucket → the override is deleted → `backend.hcl` generated → `init -reconfigure` | everything with the S3 state                                                                       |
| **C. `teardown.sh`**                                      | the override is copied back, `backend.hcl` **stays**                                                   | back to A, nothing to do by hand                                                                   |

- **Safety check in B:** if the local `terraform.tfstate` has resources, something was applied in local mode.
  Deleting the override would lose that state and orphan the resources in AWS, so the script stops instead.
- **Why `backend.hcl` may stay after a teardown:** the bucket name is deterministic
  (`<project>-tfstate-<account>-<region>`): the next `apply-all.sh` creates exactly the same bucket.
- **Why never apply in local mode:** the real state is in S3; a local apply would create everything a second time.

### The teardown order: delete what a controller created while the controller still runs

| Step | What                                                                                                          | Why here                                                                                                                                                                                                   |
| ---- | ------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1    | GitHub CI off                                                                                                 | no CI run against a disappearing environment                                                                                                                                                               |
| 2    | every project namespace (not the platform's)                                                                  | its PVCs: the EBS CSI driver deletes the volumes; its LoadBalancer Services / routes: the LB controller deletes the load balancers. Later both controllers are gone and these would be orphaned and billed |
| 3    | Karpenter NodePools, then wait for its EC2 instances                                                          | Karpenter nodes are not in the state (md 13.4)                                                                                                                                                             |
| 4    | `terraform destroy` platform                                                                                  | the Gateway goes before the LB controller (`depends_on`), so its NLB is deleted too                                                                                                                        |
| 5    | leftover check: load balancers (tag `elbv2.k8s.aws/cluster`), Karpenter instances, unattached EBS CSI volumes | the first two would block the VPC delete: stop with a clear message instead of a 20-minute hang                                                                                                            |
| 6    | `terraform destroy` infra                                                                                     | ECR: `ecr_force_delete` decides whether repositories with images can go                                                                                                                                    |
| 7    | the state bucket                                                                                              | see below                                                                                                                                                                                                  |
| 8    | local: kubeconfig entries, override copied back                                                               | ready for local plans and the next run                                                                                                                                                                     |
| 9    | report: anything still tagged `Project=<project>`                                                             | the tagging API can list a deleted resource for a while: check those in the console                                                                                                                        |

_Updated after live test 1:_ a Gateway step (4) and a security group cleanup (6) were added, and the report (10)
now checks what still costs money. The order is now 10 steps; see "Live test 1", problem 3.

**The state bucket and `prevent_destroy`.** `prevent_destroy` cannot take a variable, and the code must not be edited
for a teardown. Terraform **override files can change lifecycle arguments**, so the script writes a temporary
`terraform/bootstrap/zz_teardown_override.tf` (git-ignored: `*_override.tf`):

```hcl
resource "aws_s3_bucket" "tfstate" {
  force_destroy = true          # Terraform empties the bucket, every object VERSION included
  lifecycle {
    prevent_destroy = false
  }
}
```

Then `apply -target=aws_s3_bucket.tfstate` (`force_destroy` into the state), `destroy`, and the file is removed
(a `trap` removes it even if a step fails). Everything goes through Terraform, no manual `aws s3` cleanup.
Alternative: empty the bucket with the AWS CLI and delete it by hand: more code, outside Terraform.

### The smoke test: what a working platform means

| Test                                                                                | What it proves                                                  | md    |
| ----------------------------------------------------------------------------------- | --------------------------------------------------------------- | ----- |
| HTTPRoute (`Host: smoke.example`) → Gateway → Envoy → NLB → pod, HTTP 200           | the whole traffic path, LB controller included                  | 13.5  |
| the same route from a namespace WITHOUT `gateway-access=true` → `Accepted=False`    | the Gateway's `allowedRoutes` isolation                         | 13.6  |
| PVC + a pod that writes to it                                                       | gp3 default StorageClass, EBS CSI driver, its Pod Identity role | 9.6   |
| a pod with `nodeSelector: karpenter.sh/nodepool: default` → a new node              | Karpenter: node role, access entry, discovery tags, NodePool    | 13.4  |
| `kubectl auth can-i '*' '*'` yes; a ServiceAccount without RBAC cannot list secrets | access entries, RBAC default deny                               | 7, 12 |

Temporary namespaces, deleted by a `trap` at the end (also after a failure or Ctrl+C). `.example` is a reserved test
domain (RFC 2606). Images from ECR Public (no Docker Hub rate limit); TODO: pin them by digest.

### How the CI gets the values of a git-ignored tfvars

The tfvars never goes into git. The scripts copy values from YOUR machine into GitHub's separate, encrypted storage;
a job writes them back into a file on its throw-away runner.

```text
your machine                                            GitHub (repository settings, not the code)
terraform/infra/terraform.tfvars
  ├─ github-setup.sh:      2 values ── gh variable set ─► variables: AWS_REGION, PROJECT_NAME (readable)
  └─ github-ci-secrets.sh: the WHOLE file ─ gh secret set ► secret INFRA_TFVARS (encrypted, write-only)
                                                               │ every CI run
                                                               ▼
                                         printf '%s\n' "$INFRA_TFVARS" > terraform.tfvars   (on the runner)
```

|                   | Variables                                            | Secrets                                                                 |
| ----------------- | ---------------------------------------------------- | ----------------------------------------------------------------------- |
| Ours              | `AWS_REGION`, `PROJECT_NAME`, `CI_AWS_ENABLED`       | `INFRA_TFVARS`, role ARNs, `STATE_BUCKET`                               |
| Who can read them | anyone with access to the repo, in settings and logs | nobody, not even the owner: they can only be overwritten; `***` in logs |

- The variables are not for Terraform: the workflows need the region before any tfvars exists (OIDC login,
  `init -backend-config`), and `ecr-push.yml` needs the project name without running Terraform.
- Only the infra root needs a tfvars in CI. For `validate` (bootstrap, platform) no values are needed.
- **A secret is a copy:** after a change in the local tfvars (e.g. a new IP), run `github-ci-secrets.sh` again.

### Two manual gates before an apply

"Approval" means three different things on GitHub:

| Gate                            | Where                          | Who                             | Here                                                                  |
| ------------------------------- | ------------------------------ | ------------------------------- | --------------------------------------------------------------------- |
| Pull request review ("Approve") | the pull request               | ANOTHER person reviews the code | 0 required: in a solo repo you cannot approve your own pull request   |
| **Merge**                       | the pull request               | whoever merges                  | manual; only when the 4 checks are green and the branch is up to date |
| **Environment approval**        | the apply job, AFTER the merge | the reviewer of `production`    | manual; the job waits until you approve                               |

```text
pull request → checks + plan summary (automatic) → YOU merge (gate 1)
             → the apply job starts and WAITS → YOU approve production (gate 2) → plan + apply
```

In a team the review is a third gate: `required_approving_review_count: 1` in the ruleset. The first live test
uses a pull request that only changes a comment: the plan has no changes, so after the approval the apply step is
skipped. It tests the path (OIDC, roles, secrets, approval), not a change.

### `workflow_dispatch` and `workflow_call`: one workflow, two entrances

| Trigger             | What it is                                        | How it is started                                                                                |
| ------------------- | ------------------------------------------------- | ------------------------------------------------------------------------------------------------ |
| `workflow_dispatch` | a manual button, with a form for the `inputs`     | Actions tab → Run workflow, or `gh workflow run ecr-push.yml -f app=backend`                     |
| `workflow_call`     | the workflow as a FUNCTION another workflow calls | a caller job: `uses: ./.github/workflows/ecr-push.yml`, `with: app: backend`, `secrets: inherit` |

|                   | Function                | React                       | `workflow_call`                  |
| ----------------- | ----------------------- | --------------------------- | -------------------------------- |
| definition        | `function ecrPush(app)` | `function EcrPush({ app })` | `ecr-push.yml`                   |
| parameters        | `app`                   | props                       | `inputs: app`                    |
| secret parameters | –                       | –                           | `secrets: AWS_ROLE_ECR_PUSH_ARN` |
| call              | `ecrPush("backend")`    | `<EcrPush app="backend" />` | `uses:` + `with: app: backend`   |

- `app` is a **folder name under `apps/`**: `backend` → `apps/backend/Dockerfile`, ECR repository
  `<project>/backend`, image `<project>/backend:<git sha>`. `type: string` only says text; the first step checks it
  (regex + the Dockerfile must exist). `type: choice` would be a dropdown, but a template cannot know the apps.
- A called workflow does NOT see the repository secrets by default: only what the caller passes. `secrets:` under
  `workflow_call` declares what it needs; the caller passes them (`secrets: inherit`). A manual run reads the
  repository secrets directly.
- In both cases the value is `inputs.app`: the code does not need to know which entrance was used.

### Bash details worth knowing (from these scripts)

| Construct                                               | Meaning                                                                                        |
| ------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| `set -euo pipefail`                                     | `-e` stop on error, `-u` an unset variable is an error, `pipefail` `a \| b` fails if `a` fails |
| `source file`                                           | run the file in THIS shell: its functions and variables stay available                         |
| `"${BASH_SOURCE[0]}"`                                   | the path of the current script file (works from any folder)                                    |
| `trap cleanup EXIT`                                     | run `cleanup` when the script ends, also after an error or Ctrl+C                              |
| `"${@:2}"`                                              | all arguments from the 2nd: `tf infra plan` → `terraform -chdir=…/infra plan`                  |
| `[[ " $list " == *" $x "* ]]`                           | is `$x` a word of the space-separated `$list`                                                  |
| `cmd <<< "$var"` / `cmd < file`                         | a variable / a file as the command's input (stdin)                                             |
| `<< EOF … EOF` / `<< 'EOF' … EOF`                       | a heredoc with / without `$variable` expansion                                                 |
| `SECONDS`                                               | bash counts the seconds since the start by itself                                              |
| `if cmd; then … else … fi` instead of `cmd && a \|\| b` | `a \|\| b` would also run `b` when `a` fails (shellcheck SC2015)                               |
| `shopt -s nullglob`                                     | a glob without a match becomes empty, not the pattern text                                     |
| `sed -nE 's/…(x)…/\1/p'`                                | print only the matching lines, replaced by the captured part (`tfvar`)                         |

`tfvar` reads only one-line, quoted string values (`region = "eu-west-1"`); `tfvar_raw` reads unquoted ones
(`enable_karpenter = true`). Lists and objects are never parsed: the whole file goes to CI as one secret.

### Checked, not run yet

_Run in live test 1 (2026-12-14): see the next chapter._

`bash -n` (syntax) and shellcheck are clean on every script; the helpers of `common.sh` were tested on their own.
`github-setup.sh` needs no AWS: run it once after the refactor (expected: `updated`, `already there`).
`apply-all.sh`, `github-ci-secrets.sh`, `smoke-test.sh` and `teardown.sh` run for the first time in the live hour.

### Useful commands (scripts)

```bash
./scripts/github-setup.sh                      # repository settings (idempotent)
./scripts/apply-all.sh                         # build everything, plan + approval per root
./scripts/github-ci-secrets.sh                 # connect CI (again after a tfvars change)
./scripts/github-ci-secrets.sh --disable       # disconnect CI
./scripts/smoke-test.sh [--skip-karpenter]     # test the platform
./scripts/teardown.sh                          # destroy everything (type the project name)

bash -n scripts/*.sh scripts/lib/common.sh     # syntax only, runs nothing
shellcheck -x scripts/*.sh scripts/lib/common.sh   # -x: follow the `source` of common.sh
```

## Before the first live run: a shared AWS account

### The situation

The account I use is not mine alone: a learning account in an AWS Organization, managed by another account, with
more than a dozen IAM users. Others work mostly in another region; this template runs in its own region on purpose.
**Design principle:** the template must work in an own account AND in a shared one inside an organization.

What is shared even with separate regions:

| Shared                     | Why it matters                                                                  | How the template handles it                                                               |
| -------------------------- | ------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------- |
| IAM (roles, policies)      | IAM is global: a name clash is a failed apply                                   | every name starts with `<project_name>`                                                   |
| the GitHub OIDC provider   | ONE per account for `token.actions.githubusercontent.com`; maybe someone else's | `create_github_oidc_provider = false`: looked up, never deleted by our destroy            |
| S3 bucket names            | global across ALL accounts                                                      | `<project>-tfstate-<account>-<region>`                                                    |
| service quotas             | per account and region: e.g. 5 Elastic IPs by default, used by everyone         | `apply-all.sh` checks the free Elastic IPs before the apply                               |
| the bill                   | one bill for everyone                                                           | an `Owner` tag on everything (below); a budget for the whole account would watch everyone |
| "which resource is whose?" | a leftover check by type would list other people's resources too                | `teardown.sh` filters by `Project` AND `Owner`                                            |

Checked before the run, read-only: the IAM policy simulator (`aws iam simulate-principal-policy`) for every action
the roots need (EKS, EC2 VPC/NAT/EIP/RunInstances, ELB, IAM incl. `PassRole` and the OIDC provider, S3, ECR, SQS,
EventBridge, logs): all allowed, also by the organization's SCPs. `ec2 run-instances --dry-run` for the instance
types. In the region: only the default VPC, no cluster, 0 of 5 Elastic IPs used.

### Decisions

| Decision                        | Chosen                                                                                                                      | Alternatives and why not                                                                                              |
| ------------------------------- | --------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------- |
| Who owns a resource             | an `owner` variable (a short handle, validated: no e-mail) → `Owner` tag next to `Project`                                  | `Project` alone: two people could pick the same project name; an e-mail: personal data in every tag                   |
| Tags on what controllers create | `resource_tags = {Project, Owner}` passed to every controller (table below)                                                 | `default_tags` only: they never reach what a controller creates through its own AWS calls                             |
| Elastic IPs                     | `apply-all.sh`: free = quota − used + ours; stop if less than the NAT gateways need                                         | no check: the apply fails after ~10 minutes with half the network created                                             |
| The CI copy of the tfvars       | `github-ci-secrets.sh` stores a SHA-256 of the file (`INFRA_TFVARS_SHA256`); `apply-all.sh` warns if the local file differs | upload on every `apply-all.sh`: updating CI should be a deliberate step; no check: CI plans with old values unnoticed |
| Images in the smoke test        | pinned by digest (`image:tag@sha256:…`)                                                                                     | a tag only: a tag can be moved to another image                                                                       |
| A budget for the account        | not now (phase 8: a tag-based cost guardian)                                                                                | an account budget: in a shared account it watches everyone's spending                                                 |

**Who tags what.** `default_tags` in the provider reach only what Terraform itself creates. Everything else needs
the tags passed explicitly:

| Created by                         | What                               | How it gets `Project` + `Owner`                         | Checked in live test 1          |
| ---------------------------------- | ---------------------------------- | ------------------------------------------------------- | ------------------------------- |
| Terraform                          | VPC, EKS, IAM, S3, ECR, NAT, …     | provider `default_tags`                                 | ✅ tagging API                  |
| LB Controller                      | NLB, listener, target group, SGs   | Helm value `defaultTags`                                | ✅ tagging API                  |
| Karpenter                          | EC2 instances and their volumes    | `EC2NodeClass.spec.tags` (karpenter-nodes chart)        | ✅ a terminated instance's tags |
| EBS CSI driver                     | the volumes of PVCs                | addon configuration `controller.extraVolumeTags`        | ✅ CloudTrail `CreateVolume`    |
| the managed node group (EKS + ASG) | the system nodes and their volumes | launch template `tag_specifications` (instance, volume) | ❌ missing → fixed in PR #12    |

`helm show values <chart> | grep defaultTags` and `aws eks describe-addon-configuration … | jq` show whether a setting
exists in the used version, before any apply.

## Live test 1 (2026-12-14)

The first run of the whole lifecycle in AWS: `apply-all.sh` → CI → `smoke-test.sh` → `teardown.sh`, the same day.
Everything was logged with `script -a ~/live-run-<date>.log` (outside the repo: it holds account IDs and my IP).

### Steps

| Step                       | Command                                                        | What it checks                                                      | Result                                                                                                        |
| -------------------------- | -------------------------------------------------------------- | ------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------- |
| pre-flight                 | `git status`, tfvars, IP, `ls` state, AWS lists                | clean main, same project/owner/region, IP, local mode, no leftovers | ✅                                                                                                            |
| bootstrap                  | `apply-all.sh`                                                 | the state bucket                                                    | ✅ 6 added                                                                                                    |
| infra                      | `apply-all.sh`                                                 | VPC, EKS, node group, addons, ECR, CI roles                         | ✅ 54 added, 13m23s; 2 Bottlerocket nodes `Ready`                                                             |
| GitHub CI connected        | `apply-all.sh` → `github-ci-secrets.sh`                        | secrets, variables, `CI_AWS_ENABLED=true`                           | ✅ repository + `production` environment secrets                                                              |
| platform                   | `apply-all.sh`                                                 | LB Controller, Karpenter, Envoy Gateway                             | ✅ 39 added; whole `apply-all.sh` 17m57s; no failing pod; Gateway address printed                             |
| Envoy namespace, tags      | `kubectl get deploy,svc -A -l …`, tagging API                  | where the proxy runs; which resources carry `Owner`                 | ✅ `envoy-gateway-system`; ❌ the system nodes untagged (problem 4)                                           |
| CI plan (PR, comment only) | `gh pr checks --watch`                                         | the plan role through OIDC                                          | ❌ `Not authorized to perform sts:AssumeRoleWithWebIdentity` (problem 1) → fixed live → ✅ `No changes`, 32 s |
| CI apply (after the merge) | approve `production`, `gh run watch`                           | the apply role, the environment approval                            | ✅ 29 s; the apply step skipped (no changes)                                                                  |
| smoke test                 | `smoke-test.sh`                                                | 5 tests                                                             | ❌ storage: PVC `Pending` (problem 2); the other 5 checks ✅; Karpenter launched a `t8i.small`; 5m32s         |
| fix, smoke test again      | `terraform apply` (platform), `smoke-test.sh --skip-karpenter` | the gp3 default StorageClass                                        | ✅ 1 added; 5/5 PASS, 24 s                                                                                    |
| EBS volume tags            | CloudTrail `lookup-events` `CreateVolume`                      | `extraVolumeTags` (the volume was already deleted)                  | ✅ `Owner`, `Project` on the PVC volume                                                                       |
| teardown                   | `teardown.sh`                                                  | everything deleted, nothing billed left                             | ✅ 21m42s, but the VPC delete waited ~12 min for two security groups (problem 3)                              |
| after the teardown         | `describe-*` per resource type (below)                         | instances, volumes, NAT, EIPs, ENIs, subnets, VPC, cluster, bucket  | ✅ instances `terminated`, NAT `deleted`, the rest gone                                                       |

The environment ran about 1.5 hours. The cost comes from Cost Explorer a day later (it lags 24-48 hours), then
`COST_PER_HOUR_USD` in `apply-all.sh` gets the real number.

### Problem 1: the CI could not assume its role (GitHub's immutable OIDC subject)

- **Symptom:** the `terraform-plan` job, at `configure-aws-credentials`: `Could not assume role with OIDC: Not
authorized to perform sts:AssumeRoleWithWebIdentity`, 12 retries.
- **Checked (read-only):** the role's trust policy (`aws iam get-role … AssumeRolePolicyDocument`), the provider's
  audience (`aws iam get-open-id-connect-provider`), and the repo's subject format:
  `gh api repos/<owner>/<repo>/actions/oidc/customization/sub`.
- **Cause:** the repo had `"use_immutable_subject": true`. Then the token's `sub` is
  `repo:<owner>@<owner id>/<repo>@<repo id>:pull_request`, the role expected `repo:<owner>/<repo>:pull_request`, and
  `StringEquals` refused it. The ids do not change when a repo is renamed or deleted and recreated with the same
  name, so a new repo with an old name cannot get in. That is the security reason, and why it is the default now.
- **Fix (PR #10):** `github_repo` replaced by `github_oidc_subject_prefix`: exactly what GitHub sends, without the
  situation part. The module adds `:pull_request`, `:environment:production`, `:ref:refs/heads/main`. Validation:
  `repo:owner/repo` or `repo:owner@123/repo@456`. `apply-all.sh` compares the tfvars value with the `gh api` answer
  and stops if they differ. Applied live (`3 to change`: the trust policies), `github-ci-secrets.sh` again (the
  tfvars changed), then the PR's plan ran.
- **Lesson:** a value the CLOUD side decides (here GitHub's token format) is checked against the source, not
  assumed. One variable for one fact: the old `github_repo` and a new prefix could drift apart.

Example (documentation values):

```text
the role expected:  repo:my-org/my-repo:pull_request
GitHub sent:        repo:my-org@123456/my-repo@987654321:pull_request
```

### Problem 2: a PVC stayed `Pending` ("no storage class is set")

- **Symptom:** smoke test 3: `storage probe did not succeed`; `kubectl describe pvc`: `FailedBinding … no persistent
volumes available for this claim and no storage class is set`; the PVC's StorageClass empty.
- **Checked:** `kubectl get storageclass`: only `gp2` (in-tree `kubernetes.io/aws-ebs`), NOT the default.
  `git log -S gp3 -- terraform/platform` and `wc -l storage.tf`: the file was empty since the start.
- **Cause:** phase 5 planned and documented a default gp3 StorageClass, the file was created, the code never
  written. Older EKS versions marked `gp2` as default, so it would not have shown; newer ones do not.
- **Fix (PR #11):** `storage.tf`: `kubernetes_storage_class_v1 "gp3"`, default annotation, `ebs.csi.aws.com`,
  `type = gp3`, `encrypted = true`, `WaitForFirstConsumer`, `Delete`, volume expansion on. Applied live (1 added),
  smoke test 5/5.
- **Lesson:** documentation (notes, README, script messages) can claim what the code does not do; only a run proves
  it. A test that uses the DEFAULT (no `storageClassName`) found it; a test naming `gp3` would have failed
  differently, but also failed.
- Good to know: Kubernetes assigns a default StorageClass that appears later to PVCs still waiting without one
  (retroactive default, GA since 1.28).

### Problem 3: the VPC delete waited for two security groups

- **Symptom:** the teardown's `infra` destroy: `aws_vpc … Still destroying` for ~12 minutes.
- **Checked (read-only):** `describe-security-groups --filters Name=vpc-id,…`: two left, both created by the LB
  Controller: `k8s-<namespace>-<service>-…` (the NLB's managed SG) and `k8s-traffic-<cluster>-…` (the shared backend
  SG between the nodes and every load balancer of the controller). No network interfaces, no subnets left.
- **Cause:** the controller deletes the security groups a little AFTER the NLB (when its network interfaces are
  released). The platform destroy removed the controller right after the NLB, so nobody cleaned them up. A VPC with
  a security group in it cannot be deleted, and Terraform retries until its timeout.
- **Fix now:** deleted by hand (`aws ec2 delete-security-group`, they were ours: our cluster's tag, our VPC,
  attached to nothing); the destroy went on at once.
- **Fix in the template (PR #12):** `teardown.sh` step 4 deletes the Gateways while the LB Controller still runs (not
  the Service: Envoy would recreate it) and waits until the load balancers and every security group tagged
  `elbv2.k8s.aws/cluster=<cluster>` are gone. Step 6 deletes any that are still left (after an interrupted run) and
  stops with a clear message if one is still in use. The controller's load balancers are found with
  `elbv2 describe-load-balancers` + `describe-tags`, not the tagging API: that one lists deleted resources for
  minutes, and a wait loop on it would never end.
- **Lesson:** "delete what a controller created while the controller still runs" includes what it deletes LAST.
  Wait for the result, not for the command.

### Problem 4: the system nodes had no `Project` / `Owner` tag

- **Symptom:** the tagging API listed no `ec2:instance` and no `ec2:volume`; `describe-instances` by
  `eks:cluster-name`: both system nodes without the two tags.
- **Cause:** the launch template got `default_tags`, but the instances and volumes the node group launches from it
  only get what is in its `tag_specifications` (there: only `Name`).
- **Fix (PR #12):** `tag_specifications` for `instance` (`merge(resource_tags, {Name})`) and `volume`. The teardown
  report also searches by `eks:cluster-name` (EKS puts it on every node), so untagged nodes are found anyway.
- **Not dangerous here:** the destroy deletes the node group, its Auto Scaling group terminates the instances, the
  volumes have `delete_on_termination`. The tags are for finding and for the bill, not for deleting.

### Small findings

- **The CI plan summary** had an empty code block under `No changes`: the block is printed only if there are
  changes now, and `jq` reads `.resource_changes[]?` (no error when the list is missing). PR #12; not seen live yet:
  after the teardown the CI is off.
- **A platform-only PR does not start the apply workflow:** a PR that only touches `terraform/platform` does not
  start `terraform-apply` (it watches the infra root): nothing to approve.
- **Karpenter picked a `t8i.small`** (on-demand): the NodePool allows instance families by requirements, not a fixed
  type, so new generations show up by themselves.

### Working in the terminal: lessons of the day

| What happened                                                                                  | Why                                                                                                                   | Lesson                                                                                                     |
| ---------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| `script -a log` and `date; time ./scripts/apply-all.sh` pasted together: only `script` started | `script` starts a NEW shell on a new pseudo-terminal; the other pasted lines were still in the input of the OLD shell | type the `script` line alone, the next command at the new prompt. Check: `ps -o comm= -p $PPID` → `script` |
| hours later, `exit` closed `script`, and the "lost" `apply-all.sh` started in the outer shell  | the lines were not lost: they waited in the outer shell's input and ran when it got control back                      | dangerous with `apply-all.sh` or `teardown.sh`; here the `[y/N]` question stopped it (Enter = no)          |
| a folder copied in the IDE with "replace": the other scripts were gone                         | "replace" replaces the whole folder, "merge" only the files                                                           | bring back deleted files: `git ls-files --deleted -z \| xargs -0 git restore --`                           |
| after `unzip` the commit showed `mode change 100755 => 100644`                                 | the zip did not keep the executable bit                                                                               | look at the commit output; `chmod +x`, commit again; `git diff --summary` before committing                |
| a README from outside: every table showed as changed                                           | the repo's README is formatted by Prettier (aligned table columns)                                                    | `npx prettier --write README.md` before the diff                                                           |
| `terraform fmt -check` failed on a new file                                                    | `fmt` aligns `=` only among one-line attributes; a multi-line map (`annotations = {`) is not part of the group        | let `terraform fmt <file>` decide, do not align by hand                                                    |

### Still to verify on the next live run

- `teardown.sh` step 4: the Gateway goes, the LB Controller deletes the NLB and BOTH security groups, the VPC delete
  does not wait.
- The system nodes and their volumes carry `Project` and `Owner`.
- The CI plan summary without an empty block.
- `ecr-push.yml` with the new subject format (only plan and apply were run).

### Useful commands (live test)

```bash
# log a whole session (type it ALONE, then the next command)
script -a ~/live-run-$(date +%F).log          # ... exit

# where the Envoy proxy runs
kubectl get deploy,svc -A -l gateway.envoyproxy.io/owning-gateway-name=public

# everything with our Owner tag, counted by service:type
aws resourcegroupstaggingapi get-resources --region <region> --tag-filters Key=Owner,Values=<owner> \
  --query 'ResourceTagMappingList[].ResourceARN' --output text | tr '\t' '\n' \
  | awk -F: '{split($6,a,"/"); print $3":"a[1]}' | sort | uniq -c

# the tags of instances that are already terminated (visible for about an hour)
aws ec2 describe-instances --region <region> --filters Name=tag:karpenter.sh/nodepool,Values=* \
  --query 'Reservations[].Instances[].[InstanceId, InstanceType, State.Name, join(`,`, Tags[?Key==`Owner`].Value)]'

# the tags a volume was CREATED with (the volume itself can be gone; CloudTrail lags 5-15 minutes)
aws cloudtrail lookup-events --region <region> --lookup-attributes AttributeKey=EventName,AttributeValue=CreateVolume \
  --start-time "$(date -u -d '-30 min' +%FT%TZ)" --query 'Events[].CloudTrailEvent' --output text \
  | jq -r '"\(.responseElements.volumeId // "-"): " + ([.requestParameters.tagSpecificationSet.items[]?.tags[]? | "\(.key)=\(.value)"] | join(", "))'

# the OIDC subject format of a repo, and what a role expects
gh api repos/<owner>/<repo>/actions/oidc/customization/sub
aws iam get-role --role-name <project>-gha-plan --query 'Role.AssumeRolePolicyDocument.Statement[].Condition'

# a CI run: only the failed steps; the job summary in the browser
gh run view <run-id> --log-failed | tail -60
gh run view <run-id> --web

# what blocks a VPC delete
aws ec2 describe-security-groups --region <region> --filters Name=vpc-id,Values=<vpc> \
  --query 'SecurityGroups[?GroupName!=`default`].[GroupId, GroupName, Description]' --output table
aws ec2 describe-network-interfaces --region <region> --filters Name=vpc-id,Values=<vpc> \
  --query 'NetworkInterfaces[].[NetworkInterfaceId, Status, InterfaceType, Description]' --output table

# StorageClasses and which is the default
kubectl get storageclass
```

### For the permissions study guide (md 14.1, symptom → cause → check)

| Symptom                                                       | Cause                                                                                          | Check                                                                  |
| ------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| CI: `Not authorized to perform sts:AssumeRoleWithWebIdentity` | the token's `sub` (e.g. the immutable `owner@id/repo@id` form) does not match the trust policy | `gh api …/oidc/customization/sub` vs `aws iam get-role … Condition`    |
| PVC `Pending`: `no storage class is set`                      | no default StorageClass                                                                        | `kubectl get storageclass`                                             |
| VPC delete hangs                                              | security groups (or ENIs) a controller created, left in the VPC                                | `describe-security-groups` / `describe-network-interfaces` by `vpc-id` |

## After live test 1: the order of the next phases, and metrics-server

### The order of the next phases

| Phase | What                                                                                              | Why here                                                                                                                                                                       |
| ----- | ------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| 7     | **cost guardian** (`enable_cost_guardian`): budget, anomaly detection, a scheduled leftover check | a safety net for every live test after it, and the next phases cost more (observability: more memory, EBS volumes). Its own root, `terraform/account/`: the teardown leaves it |
| 8     | **observability** (`enable_observability`): Prometheus, Grafana, Loki                             | you SEE the cluster: the GitOps phase can be followed on your own dashboards                                                                                                   |
| 9     | **GitOps** (`enable_gitops`): Argo CD                                                             | it deploys the PROJECT's applications; the platform components stay in Terraform. The closest to a project, so the last                                                        |

_Alternative:_ GitOps before observability, and Argo CD installs the observability stack too ("everything GitOps").
Not chosen: the platform would be half Terraform, half Argo CD; until now every platform component is Terraform.

Every toggle defaults to `false`, and each phase is tested in both states. The three phases are tested locally one by
one, then together in one live test; then the notes are compressed, and the guides (`docs/guides/`) are written.

**An MCP server** (an AI assistant's read-only tools for the cluster, metrics, logs and cost) is NOT part of the
template: maybe a small separate repo, decided only when the template works.

### metrics-server: always on, no toggle

**Karpenter does not use metrics.** It watches for **Pending** pods that fit nowhere because of their **requests**
(`resources.requests`), and launches a node for them; consolidation also counts requests, not the real CPU use. The
smoke test proved it: Karpenter worked without any metrics component.

**The HPA does.** A CPU or memory based HorizontalPodAutoscaler reads the Kubernetes **resource metrics API**, served
by **metrics-server**; `kubectl top` and the VPA use it too. Custom metrics (e.g. requests per second) need Prometheus
with an adapter, or KEDA: advanced, not in the template.

| Decision                      | Chosen                                              | Alternatives and why not                                                                                       |
| ----------------------------- | --------------------------------------------------- | -------------------------------------------------------------------------------------------------------------- |
| metrics-server: toggle or not | always on                                           | behind `enable_observability`: an HPA would silently not scale without it, and it is one small pod             |
| How it is installed           | EKS addon (`metrics-server`), with the other addons | its Helm chart: one more release to keep up to date; the addon's version comes with the others (`most_recent`) |
| Where in the addon order      | AFTER the node group (`addons_after_compute`)       | before: it is a Deployment, with no node it would be `DEGRADED` (phase 3)                                      |
| IAM                           | none                                                | it reads only the kubelets, no AWS calls (md 9.6)                                                              |
| Test                          | smoke test 6: `kubectl top nodes` returns values    | only the addon status: `ACTIVE` does not prove that the metrics API answers                                    |

`kubectl get apiservice v1beta1.metrics.k8s.io` shows whether the metrics API is registered and `Available`.

## Phase 7: cost guardian (terraform/account/)

A safety net for the money, separate from the environment: it has to warn exactly when the environment is gone, or
should be. Set up once with `scripts/cost-guardian.sh`, it stays; `apply-all.sh` and `teardown.sh` do not touch it.

```text
terraform/account/            its own root, LOCAL state (like the bootstrap)
├── main.tf                   the SNS topic + e-mail subscription of the Lambda alerts
├── budget.tf                 1. AWS Budgets: monthly limit of the project's region
├── anomaly.tf                2. Cost Anomaly Detection (account-wide)
├── leftover.tf               3. hourly leftover check   ─┐
├── ai_summary.tf             4. weekly AI cost summary  ─┴─► modules/scheduled-lambda: function + its role +
├── lambda/*.py               the two functions (Python, boto3 only)       log group + schedule + scheduler role
└── terraform.tfvars.example
```

### What the account allowed (checked before writing any code)

| Check                                                         | Result                                                                     | Consequence                                                                    |
| ------------------------------------------------------------- | -------------------------------------------------------------------------- | ------------------------------------------------------------------------------ |
| `aws ce list-cost-allocation-tags`                            | `Linked account doesn't have access to cost allocation tags`               | in THIS account the costs are found by the REGION: `cost_scope = "region"`     |
| the policy simulator for `ce:UpdateCostAllocationTagsStatus`  | `allowed`                                                                  | the simulator sees IAM + SCPs only, not what a service allows a member account |
| `aws ce get-anomaly-monitors`, `aws budgets describe-budgets` | none                                                                       | no name clash; the anomaly slot is free (but see below)                        |
| `aws bedrock list-inference-profiles`                         | many Claude profiles in the region                                         | listed is not callable:                                                        |
| `aws bedrock-runtime converse` with each                      | the newest: `not available for this account`; Haiku 4.5 and Sonnet 4.6: OK | the model ID is a variable; the `.example` shows how to test one               |

**Lesson:** the simulator's `allowed` and a listed model are both "may be possible"; only the real call decides.

### `cost_scope`: the switch between an own account and a shared account

The template must work in both (the design principle of the shared-account chapter). The difference is ONE thing:
can the account activate cost allocation tags? An own (standalone) account and the management account of an
Organization can; a member account cannot. So one variable decides, for every part that reads billing data:

| Part (reads billing data)  | `cost_scope = "tag"` (own account)                             | `cost_scope = "region"` (member account, shared)                           |
| -------------------------- | -------------------------------------------------------------- | -------------------------------------------------------------------------- |
| tag activation             | `aws_ce_cost_allocation_tag` for `Project` and `Owner`         | none                                                                       |
| budget                     | `cost_filter TagKeyValue = "user:Project$<project>"`           | `cost_filter Region = <region>`                                            |
| anomaly monitor            | `CUSTOM`, its expression: the `Project` tag (only the project) | `DIMENSIONAL` / `SERVICE`: the whole account, one per account: keep it off |
| AI summary (Cost Explorer) | `Filter: Tags Project = <project>`                             | `Filter: Dimensions REGION = <region>`                                     |

The leftover check is the same in both: it reads the tags of the RUNNING resources, and plain resource tags need no
activation (neither do `teardown.sh` and the tagging API). Only COST data needs activated tags.

- **One switch, not one per part:** the reason is the account, not the part. Separate switches could disagree
  (a budget on the tag, a summary on the region) and nobody would notice.
- **A tag is activated only after it has appeared in the billing data** (a resource carries it for up to a day), and
  it counts only from then on. On a brand-new own account the first apply with `"tag"` can fail: run an environment
  once, wait a day, apply.
- `"user:Project$<project>"`: `user:` = a tag we set (AWS-generated ones start with `aws:`), `$` separates the key and
  the value; in HCL `$$` is a literal `$`.

### Decisions

| Decision                       | Chosen                                                                                                                                  | Alternatives and why not                                                                                                                                                                                    |
| ------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Where                          | a separate root, `terraform/account/`                                                                                                   | part of `infra`: the teardown would delete the guardian together with what it guards                                                                                                                        |
| State                          | local, git-ignored (like the bootstrap)                                                                                                 | the state bucket: the teardown deletes it. A second, permanent bucket: one more thing to create and pay for, for a handful of resources                                                                     |
| How it is run                  | `scripts/cost-guardian.sh plan / apply / test / destroy`                                                                                | inside `apply-all.sh` / `teardown.sh`: a different life cycle (months, not hours)                                                                                                                           |
| Toggles                        | one per part (`enable_budget`, `enable_anomaly_monitor`, `enable_leftover_check`, `enable_cost_ai_summary`)                             | one `enable_cost_guardian`: in a shared account some parts do not work or do not make sense; the root itself is optional anyway                                                                             |
| What "the project's costs" are | `cost_scope`: the `Project` tag (own account) or the region (member account)                                                            | always the region: in an own account the tag is more exact (several projects in one region); always the tag: impossible in a member account; the whole account: in a shared account it would watch everyone |
| Anomaly detection              | `"tag"`: a `CUSTOM` monitor of the project; `"region"`: account-wide, `false` in a shared account                                       | account-wide in a shared account: a monitor cannot filter on a region, it would report everyone's anomalies and take the account's only slot                                                                |
| Leftover check                 | Lambda + EventBridge Scheduler, every hour, by the Project + Owner tags                                                                 | a scheduled GitHub Actions workflow: the teardown switches CI off, so it would not run exactly when it is needed                                                                                            |
| What "leftover" means          | a cluster older than `leftover_max_hours`, OR billed resources without a cluster, older than 60 minutes                                 | any billed resource: `apply-all.sh` creates the NAT gateways before the cluster, a run in that window would be a false alarm                                                                                |
| Load balancers in the check    | `elbv2 describe-load-balancers` + `describe-tags`                                                                                       | the tagging API: it lists deleted resources for minutes (live test 1)                                                                                                                                       |
| Alert channel                  | Lambda → SNS → e-mail; budget and anomaly: their own e-mail subscribers                                                                 | SNS for everything: Budgets and Cost Explorer would need a topic policy; Slack / Chatbot: more setup for the same message                                                                                   |
| AI summary: numbers            | Cost Explorer (one request a week); the model only writes the text, the real table is in the mail too                                   | the model computes: it could get numbers wrong, and nobody would notice                                                                                                                                     |
| AI summary: model              | `eu.anthropic.claude-haiku-4-5-20251001-v1:0` (callable here, cheap, the EU profile keeps the data in the EU)                           | the newest models: not available for this account                                                                                                                                                           |
| Bedrock permission             | `bedrock:InvokeModel` on the inference profile AND on the model behind it (`arn:aws:bedrock:*::foundation-model/<id>`)                  | `bedrock:*` on `*`: least privilege. The profile can route to any region of its geography, so the model ARN needs every region (`*`)                                                                        |
| Function and scheduler roles   | two roles per function (module `scheduled-lambda`): the function's (what it may do), the scheduler's (it may only invoke this function) | one role for both: the scheduler would get the function's rights. `aws:SourceAccount` in the scheduler's trust: the confused deputy protection                                                              |
| Log group                      | created by Terraform, 14 days                                                                                                           | created by Lambda: "never expire", and it survives the destroy                                                                                                                                              |
| Runtime                        | Python 3.13, arm64, one file, boto3 only                                                                                                | dependencies: a build step and a layer for nothing                                                                                                                                                          |

### Testing it

| How                                                                                            | What it proves                                              | Cost                          |
| ---------------------------------------------------------------------------------------------- | ----------------------------------------------------------- | ----------------------------- |
| `python3 -m py_compile`, `ruff`; the handlers with mocked AWS calls (three cases of the check) | the code and the decision logic                             | –                             |
| `DRY_RUN=1 python3 leftover_check.py` (env vars in its docstring)                              | the real read calls with YOUR rights, the mail only printed | –                             |
| `DRY_RUN=1 python3 cost_summary.py`                                                            | Cost Explorer + Bedrock for real, the mail only printed     | 0.01 USD + a little model use |
| `terraform validate`, `plan` with the toggles on and off                                       | the Terraform side, both states                             | –                             |
| `scripts/cost-guardian.sh apply` + `test`                                                      | the whole chain: schedule, roles, function, SNS, the mail   | cents                         |

### How it works, part by part

**Why a separate root with a local state.** The guardian has to warn when the environment is gone (or should be).
Inside `infra` the teardown would delete it together with what it guards; with its state in the state bucket every
teardown would lose its state (the teardown deletes the bucket). So: a fourth root, a local state like the bootstrap
(`terraform/account/terraform.tfstate`, git-ignored: do not lose it; the few resources can be imported if you do).

**`need_topic`: a derived switch.** Only the two Lambda functions publish to SNS; the budget and the anomaly monitor
mail their own e-mail subscribers directly. So the topic exists only if one of the functions is on:
`need_topic = var.enable_leftover_check || var.enable_cost_ai_summary`, then `count = local.need_topic ? 1 : 0`, and
every reference is `aws_sns_topic.alerts[0]` (with `count` the resource is a list).

**The e-mail subscription** stays `PendingConfirmation` until you click the link in the mail AWS sends after the first
apply. Terraform cannot do it: AWS does not let anybody subscribe a stranger's address. The budget and anomaly mails
need no confirmation (no SNS).

**"will be read during apply" in the plan** is not a resource: a `data` block (a policy document) that refers to an ARN
that exists only after the apply (e.g. the topic's). Terraform computes it during the apply. No cost, no error.

**Budget: ACTUAL and FORECASTED.**

| Type         | Looks at                                     | Example (limit 20 USD, day 3 of the month, 6 USD spent)          |
| ------------ | -------------------------------------------- | ---------------------------------------------------------------- |
| `ACTUAL`     | what was spent this month so far             | 6 USD = 30 %: none of the 50 / 80 / 100 % alerts                 |
| `FORECASTED` | where the month will end at the current pace | 2 USD a day → about 60 USD by the end: the 100 % alert, on day 3 |

The forecast needs history (about five weeks, per the documentation): in a new account or a region that had no cost
before, only the ACTUAL alerts work at first. `tostring(var.monthly_budget_usd)`: the Budgets API wants the amount as
text. `dynamic "notification"` makes one block per entry of the `budget_alerts` map: a new alert is one new line.

**Anomaly detection: monitor + subscription.** The monitor says WHAT is watched (`DIMENSIONAL` / `SERVICE`: every
service of the whole account; `CUSTOM`: an expression, here the `Project` tag). `null` for the argument the other type
does not accept. `jsonencode()` makes the JSON the Cost Explorer expects. The subscription says WHO gets it and WHEN
(`DAILY` digest by e-mail; `IMMEDIATE` only through SNS) and from what size (`ANOMALY_TOTAL_IMPACT_ABSOLUTE >= 5`: no
mail for 30 cents).

**Why not just switch the account-wide monitor on in a shared account and ignore the others' mails:**

| Bad for    | Why                                                                                                                           |
| ---------- | ----------------------------------------------------------------------------------------------------------------------------- |
| you        | most mails would be about others: **alert fatigue**. An alert is worth something only if every one of them deserves attention |
| the others | you take the account's only "every service" monitor; and you would see their costs                                            |

**The module `scheduled-lambda`: two identities, two roles.**

```text
EventBridge Scheduler ──(scheduler role: may only start it)──► Lambda function ──(function role: what it does)──► AWS APIs
```

| Role      | Assumed by (trust)        | May do                                                                |
| --------- | ------------------------- | --------------------------------------------------------------------- |
| function  | `lambda.amazonaws.com`    | its job (read, `sns:Publish`, Bedrock) + write ONLY its own log group |
| scheduler | `scheduler.amazonaws.com` | `lambda:InvokeFunction` on THIS one function, nothing else            |

One shared role would give the scheduler (and any schedule allowed to use the role) every right of the function: the
role belongs to the identity, not to the job (md 4.2, 12.2).

**The confused deputy protection.** `scheduler.amazonaws.com` is one service for every AWS customer. Without a condition
a schedule in ANOTHER account that knows the role's ARN could try to use it: the service would act for someone else,
with your rights. `aws:SourceAccount = <our account>` in the trust policy allows only our account's schedules. (In a
shared account it does not separate the people inside the account; it keeps out everyone outside.)

**The log group is created by Terraform** (`/aws/lambda/<name>`, the name Lambda writes to, 14 days): otherwise Lambda
creates it at the first run, "never expire", outside the state, and it survives the destroy (the same trap as the EKS
log group, md 14.1). The function role may write only to this log group (`<log group ARN>:*`).

**The code: one `.py` file, zipped by `archive_file`.** Every plan writes the zip to
`modules/scheduled-lambda/.build/<name>.zip` (git-ignored: generated; the source is the `.py`; safe to delete).
`boto3` is in the Lambda runtime, so there are no dependencies to package. `source_code_hash` (the zip's checksum)
makes a code change visible to Terraform: without it a new `.py` would not be uploaded. `arm64` (Graviton): cheaper per
second for the same job. `handler = "leftover_check.handler"`: the file `leftover_check.py`, the Python function
`handler` in it.

**The module is written once and used twice** (`module "leftover_check"` in `leftover.tf`, `module "ai_summary"` in
`ai_summary.tf`, each with `count` = its toggle and its own name, code, policy, schedule and environment variables):

```text
leftover.tf   ── module "leftover_check" ─┐
ai_summary.tf ── module "ai_summary"     ─┴─► modules/scheduled-lambda/main.tf: aws_lambda_function "this"
lambda/leftover_check.py, lambda/cost_summary.py: the code (source_file)       + 2 roles, log group, schedule
```

8 resources per function: log group, function role + 2 policies (job, logs), function, scheduler role + policy,
schedule. 2 × 8 + 2 (SNS) + 1 (budget) = the 19 of the plan; with `cost_scope = "tag"` +2 (tag activation), with the
anomaly monitor +2 (monitor, subscription).

**A filtered command can be empty without an error:** `plan … | grep -E '^Plan:|^No changes'` printed nothing with every
toggle off, because the plan had only an output change (`Changes to Outputs: lambda_functions = {}`), no `Plan:` line
and no `No changes`. When a filtered output is suspiciously empty: run it without the filter, with `2>&1 | tail`.

### Tested live (2026-12-15)

| Step                                                     | What it checks                                   | Result                                                                                                                        |
| -------------------------------------------------------- | ------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------- |
| `DRY_RUN=1 python leftover_check.py` (a venv with boto3) | the real read calls with my rights, the decision | ✅ no cluster, nothing billed: "nothing to report"                                                                            |
| `DRY_RUN=1 python cost_summary.py`                       | Cost Explorer by region, the table, Bedrock      | ✅ the table (0.60 USD, 5 services, estimated); ❌ Bedrock: "Model use case details have not been submitted for this account" |
| `cost-guardian.sh apply`                                 | 19 resources                                     | ✅ 19 added, ~20 s (the two functions 13 and 19 s)                                                                            |
| subscription confirmed, `list-subscriptions-by-topic`    | the e-mail channel                               | ✅ an ARN, not `PendingConfirmation`                                                                                          |
| `cost-guardian.sh test`                                  | function roles, code, environment, SNS → mail    | ✅ both `StatusCode 200`, both mails arrived; the summary mail with the table and the Bedrock error in place of the text      |
| `cost-guardian.sh destroy` + `describe`/`list` per type  | nothing left                                     | ✅ 19 destroyed; no function, schedule, budget, topic (`None` from `describe-budgets` = no budgets at all)                    |

**The Anthropic use case form.** Before the first use of Anthropic models, an AWS account has to submit a short,
one-time use case form (company or person, website, industry, internal or external users, what it is for): Bedrock
console → Model catalog → an Anthropic model. It is account-wide (in a shared account it is valid for everyone), free,
and takes about 15 minutes to become valid. The morning CLI test with the same model answered "OK", the Lambda a few
hours later got `ResourceNotFoundException`: the exact reason is unknown, the message was clear about the fix.

**The design paid off:** the model failed, the mail still went out, with the real table and the error in place of the
text. "The numbers from Cost Explorer, the text from the model" means a model error costs only the text.

**What it costs while it runs** (no environment): Lambda, Scheduler, SNS e-mail, logs, the budget: inside the free
tiers (in an Organization the free tier is shared by its accounts). The only real item: one Cost Explorer request a
week (0.01 USD) for the AI summary, about 0.05 USD a month, plus a fraction of a cent of model use. With
`enable_cost_ai_summary = false`: practically 0. `cost-guardian.sh destroy` removes everything, the subscription too; the
next apply needs a new confirmation. Kept running, it protects exactly when the environment is (or should be) gone;
destroyed together with the environment, that protection is gone too.

**Local test without changing the system Python:** Ubuntu does not let pip install into it (`externally-managed-environment`),
so a virtual environment outside the repo: `python3 -m venv ~/.venvs/aws && ~/.venvs/aws/bin/pip install boto3`, then
`~/.venvs/aws/bin/python <file>.py`.

### Useful commands (cost guardian)

```bash
./scripts/cost-guardian.sh plan | apply | test | destroy
aws sns list-subscriptions-by-topic --topic-arn "$(terraform -chdir=terraform/account output -raw sns_topic_arn)"
aws logs tail /aws/lambda/<project>-cost-guardian-leftovers --since 1h
aws scheduler list-schedules --query 'Schedules[].{name:Name,state:State}'
aws budgets describe-budgets --account-id <account> --query 'Budgets[].{name:BudgetName,spent:CalculatedSpend.ActualSpend.Amount}'
```

## Addition to phase 7 and live test 1 (2026-12-16)

**What an hour costs.** Live test 1 (2026-12-14, about 1.3 hours from the first resource to the last) cost about
0.60 USD in Cost Explorer, two thirds of it the 3 NAT gateways. `apply-all.sh` uses `COST_PER_HOUR_USD="0.5"` for its
cost warning. Cost Explorer marks the whole current month `Estimated: true` until the month is closed: the numbers of a
day are final when they stop changing (here: the same after two days), not when the flag turns `false`.

**`cost_scope = "region"` is an approximation.** The day after the cost guardian test, Cost Explorer showed
`AWS Payment Cryptography` (0.0004 USD) in the project's region, a service the project never used: someone else in
the shared account. In a member account the region filter counts everyone's costs in that region; only the `Project`
tag (`cost_scope = "tag"`, own or management account) is exact.

## Phase 8: observability (terraform/platform/modules/observability/)

Metrics and logs of the cluster, optional: `enable_observability` in `terraform/platform/terraform.tfvars` (default in
the `.example`: `false`). It is part of the `platform` root, so `apply-all.sh` builds it and `teardown.sh` removes it.

```text
terraform/platform/
├── main.tf                          module "observability" (count = enable_observability ? 1 : 0)
├── variables.tf                     enable_observability (needs enable_karpenter) + observability { chart versions,
│                                    retention_days, prometheus_volume_gi, loki_volume_gi }
├── outputs.tf                       grafana_admin_password (sensitive), grafana_port_forward
└── modules/observability/
    ├── main.tf                      namespace monitoring, a random Grafana password in the Secret grafana-admin
    ├── prometheus.tf                kube-prometheus-stack: Prometheus, Alertmanager, Grafana, node-exporter,
    │                                kube-state-metrics, the Prometheus operator
    ├── loki.tf                      Loki, SingleBinary, logs on a gp3 volume
    ├── alloy.tf                     Alloy, a DaemonSet: collects the pod logs, sends them to Loki
    ├── values/*.yaml                the Helm values (what differs from the chart defaults)
    └── config/pod-logs.alloy        Alloy's pipeline: discover pods -> labels -> read logs -> push to Loki
```

```text
  pods' logs ──(Kubernetes API)──► Alloy (on every node) ──► Loki ──┐
                                                                     ├──► Grafana (port-forward, localhost:3000)
  kubelets, node-exporter, ──(scrape)──► Prometheus ─────────────────┘
  kube-state-metrics, ServiceMonitors
```

### Decisions

| Decision                    | Chosen                                                                                                                                 | Alternatives and why not                                                                                                                                                                   |
| --------------------------- | -------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Toggle                      | `enable_observability`, default `false`; the validation demands `enable_karpenter = true`                                              | always on: about 10 more pods and two volumes for every test run, even when nobody looks at them                                                                                           |
| Where it runs               | Karpenter nodes (`nodeSelector: node-role: apps`); the DaemonSets (node-exporter, Alloy) on every node                                 | the system nodes: 2 × t3.medium hold at most 17 pods each, most of them taken by the platform                                                                                              |
| Metrics                     | kube-prometheus-stack 96.2.2 (Prometheus operator v0.95.2): one chart with Prometheus, Grafana, Alertmanager, the exporters and rules  | Amazon Managed Prometheus + Managed Grafana: costs more, needs IAM and SSO setup; separate charts: more versions to keep in step                                                           |
| Logs                        | Loki (chart 7.7.0), `SingleBinary`, 1 replica, filesystem on a gp3 PVC                                                                 | `SimpleScalable` (the chart default): 3+ components and an object store (S3) for a test cluster; CloudWatch Logs (Container Insights): costs per GB, and the logs are not in Grafana       |
| Log collector               | Alloy (chart 1.17.0), DaemonSet, reads the logs through the Kubernetes API (`loki.source.kubernetes`)                                  | Promtail: deprecated (end of life), Alloy replaces it. Reading `/var/log/pods` from the node (hostPath): Bottlerocket's SELinux blocks containers from the host's files without privileges |
| Log labels                  | `namespace`, `pod`, `container`, `app`: few and low-cardinality                                                                        | every Kubernetes label: Loki indexes labels, too many values make it slow and big                                                                                                          |
| Grafana access              | `kubectl port-forward` only, Service type `ClusterIP`                                                                                  | an HTTPRoute on the public Gateway: a login page on the internet, it would need TLS, a domain, rate limits                                                                                 |
| Grafana password            | `random_password` → Secret `grafana-admin` (Terraform), the chart reads it (`admin.existingSecret`); root output `sensitive`           | the chart's default `prom-operator`: a known password; a tfvars value: one more secret to handle                                                                                           |
| Retention, volume size      | 2 days, 10 Gi each (`observability` object; Prometheus `retentionSize` = 85 % of the volume)                                           | longer: a test cluster lives hours; the size limit keeps a full volume from stopping Prometheus                                                                                            |
| EKS control plane           | the scheduler, controller manager, etcd, kube-proxy scraping and their alert rules switched off                                        | on: AWS runs the control plane, they cannot be reached; their targets would be "down" and their alerts would always fire                                                                   |
| Which ServiceMonitors count | all of them (`serviceMonitorSelectorNilUsesHelmValues: false`, also pods and rules)                                                    | only the chart's own: a project's ServiceMonitor would be ignored without a special label                                                                                                  |
| Teardown                    | `monitoring` in `KEEP_NAMESPACES`; Terraform deletes it in step 5; step 6 waits up to 3 minutes for the volumes (`available,deleting`) | delete it in step 2 with the project namespaces: Terraform's state would still have it, and the Prometheus objects' finalizers could hang if the operator is deleted at the same time      |
| Smoke test                  | test 7, only if the `monitoring` namespace exists: Prometheus targets up, Loki has `kube-system` logs, Grafana `/api/health`           | a port-forward in the script: a background process to start and stop. Through the API server's service proxy (`kubectl get --raw .../services/<svc>:<port>/proxy/...`) it needs nothing    |

**Later, not in this phase:** ServiceMonitors for Karpenter, the LB controller and Envoy, and a Karpenter dashboard.

### Testing it (locally, without a cluster)

| How                                                                                         | What it proves                                                                 |
| ------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------ |
| `terraform fmt -check -recursive terraform`, `terraform -chdir=terraform/platform validate` | the Terraform code                                                             |
| `plan -var enable_observability=true -var enable_karpenter=false`                           | the validation stops it ("needs enable_karpenter = true")                      |
| `helm template` with the values files (each chart)                                          | the values are real keys: node selectors, no control-plane monitors, retention |
| `bash -n`, `shellcheck -x` on the scripts                                                   | the teardown and smoke test changes                                            |

A real `plan` of the `platform` root needs the cluster (the providers read it): the full test is the next live run.

### Still to verify on the next live run

- all pods of `monitoring` `Running`, on Karpenter nodes (`kubectl -n monitoring get pods -o wide`)
- smoke test 7: targets up, Loki logs, Grafana healthy; Grafana through the port-forward with the output password
- teardown: the `monitoring` namespace does not hang (finalizers), the two volumes are gone, no warning in step 6

### Working in the terminal: lessons of phase 8

- After a teardown the remote roots are in local mode (`backend_override.tf`): `terraform -chdir=terraform/<root> init
-reconfigure` before a local `validate` or `plan` ("Backend type changed from s3 to local").
- `apt install shellcheck` gives an older version (0.9): it reports `SC2317` where the newer ones use `SC2329`, and a
  few `info` notes. `snap install shellcheck` gives the current one. The CI does not run shellcheck.
- A Terraform output of a sensitive value must be `sensitive = true` too, or Terraform stops: "Output refers to
  sensitive values". It protects against printing secrets by accident.

### Useful commands (observability)

```bash
kubectl -n monitoring get pods -o wide
terraform -chdir=terraform/platform output -raw grafana_admin_password
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80        # http://localhost:3000, admin
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090   # Status -> Targets
kubectl get --raw /api/v1/namespaces/monitoring/services/loki:3100/proxy/loki/api/v1/label/namespace/values
kubectl -n monitoring logs ds/alloy
kubectl -n monitoring get pvc
```

## After phase 8: a cost guardian reminder in the lifecycle scripts

`apply-all.sh` warns in its cost block if the cost guardian is not installed ("nothing warns you if you forget the
teardown"), `teardown.sh` reminds at the end that it still runs and how to remove it. Only messages: neither script
installs or removes it, the cost guardian has its own life cycle (step 9 of the README).

| Decision           | Chosen                                                                                                                      | Alternatives and why not                                                                                                             |
| ------------------ | --------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| How it is detected | `cost_guardian_installed` in `lib/common.sh`: the LOCAL state `terraform/account/terraform.tfstate` has resources (`jq -e`) | ask AWS (the SNS topic, the schedules): depends on which toggles are on, and needs more rights; `terraform state list`: needs `init` |
| What it does       | `apply-all.sh`: `warn`; `teardown.sh`: `info`                                                                               | stop `apply-all.sh` without it: the guardian is optional, and in some accounts parts of it do not work                               |

**Its limit:** it knows only this machine. Installed from another machine: a false warning; deleted in the console:
it still says "installed". Hence only a message.

## Phase 9: GitOps (terraform/platform/modules/gitops/)

Argo CD deploys the PROJECT's applications from git; the platform itself stays in Terraform (decided after live
test 1). Optional: `enable_gitops` in `terraform/platform/terraform.tfvars` (default in the `.example`: `false`).
Part of the `platform` root: `apply-all.sh` builds it, `teardown.sh` removes it.

```text
terraform/platform/
├── main.tf                          module "gitops" (count = enable_gitops ? 1 : 0)
├── variables.tf                     enable_gitops (needs enable_karpenter) + gitops { argo_cd_chart_version,
│                                    repo_url (https://, public), revision, path }
├── outputs.tf                       argocd_admin_password_command, argocd_port_forward
└── modules/gitops/
    ├── main.tf                      namespace argocd, Argo CD (Helm, chart argo/argo-cd)
    ├── values/argo-cd.yaml          Karpenter nodes, no Dex, no notifications, server.insecure, small requests
    ├── apps.tf                      the local chart below, with the platform's namespaces as a deny list
    └── charts/gitops-apps/          AppProject "project" + ApplicationSet "project-apps"
k8s/apps/                            one folder per application (README.md: the rules)
```

```text
  commit to k8s/apps/backend/ ──► GitHub (public repo)
                                        ▲ reads every few minutes
            ApplicationSet "project-apps" (git directory generator: one Application per folder)
                                        │
            Application "backend" ── project: project (fixed) ──► namespace backend (created by Argo CD,
                                                                   labeled gateway-access=true)
```

### Decisions

| Decision                    | Chosen                                                                                                                                       | Alternatives and why not                                                                                                                                                                                                  |
| --------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Toggle                      | `enable_gitops`, default `false`; the validation demands `enable_karpenter = true`                                                           | always on: 5 more pods in every test run                                                                                                                                                                                  |
| What Argo CD manages        | only the project's applications                                                                                                              | "everything GitOps" (the platform too): the platform would be half Terraform, half Argo CD (decided before phase 7)                                                                                                       |
| Installation                | chart `argo/argo-cd` 10.20.12 (Argo CD v3.6.6): controller, server, repo-server, redis, applicationset controller                            | with Dex (SSO) and notifications: two more pods that a test cluster does not use                                                                                                                                          |
| Where it runs               | Karpenter nodes (`global.nodeSelector: node-role: apps`)                                                                                     | the system nodes: no room (17 pods per t3.medium)                                                                                                                                                                         |
| UI access                   | `kubectl port-forward` to the Service (plain HTTP inside the cluster: `server.insecure`)                                                     | an HTTPRoute on the public Gateway: an admin UI on the internet; without `server.insecure`: a self-signed certificate warning on every port-forward                                                                       |
| Admin password              | Argo CD generates it (`argocd-initial-admin-secret`); the output is the command that reads it                                                | `random_password` in Terraform (like Grafana): it would be in the Terraform state, and Argo CD wants a bcrypt hash                                                                                                        |
| How apps are defined        | an **ApplicationSet** (git directory generator): one Application per folder of `k8s/apps/`, made by the platform                             | "app of apps" (a root Application reading Application YAMLs from git): every YAML chooses its own `project:`, and `project: default` may deploy anything anywhere, `kube-system` too. A one-line bypass of the AppProject |
| What an app may do          | AppProject `project`: only from the project's repo, into any namespace EXCEPT the platform's (deny list), no cluster-wide objects at all     | the `default` project: no limits. Allowing `Namespace` objects: a `kube-system` Namespace manifest, later removed from git, would make `prune` delete `kube-system` (the deny list protects only namespaced objects)      |
| Namespaces                  | Argo CD creates them (`CreateNamespace`), the folder name, labeled `gateway-access: "true"`                                                  | Namespace manifests in git: see above. Without the label: no app could ever be public. The label is only the permission: without an HTTPRoute nothing is public                                                           |
| Sync                        | automatic, `prune` + `selfHeal`                                                                                                              | manual sync: not really GitOps; without `prune`, an app removed from git keeps running                                                                                                                                    |
| Repo                        | public, `https://`, no credentials (the validation checks the `https://`)                                                                    | a private repo: a deploy key or a GitHub App in an Argo CD repository Secret: a later step                                                                                                                                |
| New image versions          | not in the platform: the project's CI writes the image tag (the commit SHA) into the manifests                                               | Argo CD Image Updater: one more component; `latest`: git does not change, Argo CD sees nothing, no rollback                                                                                                               |
| AppProject + ApplicationSet | a local chart (`charts/gitops-apps`, `ci/test-values.yaml` for the CI)                                                                       | `kubernetes_manifest`: it checks the CRDs at plan time, but they only come with the Argo CD release in the same apply (the same reason as `karpenter-nodes`)                                                              |
| Teardown                    | step 2 deletes the ApplicationSets and Applications FIRST (and waits), then the project namespaces; `argocd` in `KEEP_NAMESPACES`            | namespaces first: `selfHeal` recreates them, and after step 5 the Applications' finalizer (`resources-finalizer.argoproj.io`) could never be removed: the `argocd` namespace would hang                                   |
| Smoke test                  | test 8, only if the `argocd` namespace exists: `/healthz` of the server, and the ApplicationSet's `ErrorOccurred = False` (it read the repo) | only the pods: a wrong or private repo URL would not show up                                                                                                                                                              |

**Two lists that must stay the same:** `KEEP_NAMESPACES` in `scripts/teardown.sh` and `platform_namespaces` in
`terraform/platform/modules/gitops/apps.tf` (+ `argocd`). A new platform namespace goes into both.

**Not in this phase:** a private repo (deploy key), Argo CD Image Updater, notifications, SSO, changing the admin
password and deleting `argocd-initial-admin-secret` (the Argo CD docs recommend it; a test cluster lives for hours).

### Testing it (locally, without a cluster)

| How                                                                                              | What it proves                                                                     |
| ------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------- |
| `plan -var enable_gitops=true -var enable_karpenter=false`; a `git@` URL and a `/k8s/apps` path  | the three validations stop the plan                                                |
| `helm template argo-cd argo/argo-cd --version 10.20.12 -f values/argo-cd.yaml`                   | 4 Deployments + 1 StatefulSet, no Dex, `server.insecure`, node selector            |
| `helm lint` / `helm template` of `charts/gitops-apps` with `ci/test-values.yaml`; without values | the 8 deny entries, `{{ .path.basename }}` left for Argo CD; `repoURL is required` |
| `terraform validate`, `bash -n`, `shellcheck`                                                    | the Terraform code, the teardown and smoke test changes                            |

**A lesson of the day:** `helm template t ...` names everything after the release `t` (`t-argocd-server`). The real
names come from the real release name (`argo-cd` → `argo-cd-argocd-server`): check Service names with it.

### Still to verify on the next live run

- all pods of `argocd` `Running`, on Karpenter nodes; smoke test 8 passes (`0 applications` with an empty `k8s/apps/`)
- one real app: a temporary folder in `k8s/apps/` on the branch Argo CD follows → Application `Synced` + `Healthy`,
  the namespace has the label, a manual `kubectl scale` is changed back, removing the folder removes the app
- a folder named like a platform namespace (e.g. `monitoring`) fails to sync (the AppProject's deny)
- teardown: the applications are deleted in step 2, the `argocd` namespace does not hang

### Useful commands (GitOps)

```bash
kubectl -n argocd get pods -o wide
kubectl -n argocd get applicationset project-apps -o jsonpath='{.status.conditions}' | jq
kubectl -n argocd get applications                     # SYNC STATUS, HEALTH STATUS
kubectl -n argocd describe application <app>           # why it is OutOfSync or Degraded
terraform -chdir=terraform/platform output -raw argocd_port_forward
kubectl -n argocd get appproject project -o yaml       # the deny list, the source repo
```
