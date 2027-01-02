# Learning notes

Theory and structure behind this project: the _why_, not the _how to run it_ (that is in the README).
References like "md 7.3" point to chapters of my EKS permissions study guide (`docs/eks-jogosultsagok.md`).

Every decision is here with its alternatives; every trap with its lesson. The notes were compressed once, after
phase 9: the step-by-step history of finished refactors and the per-phase command lists were removed (the commands
are in one chapter at the end). The full version is in the git history: `git log --oneline -- docs/notes.md`, then
`git show <the commit before "docs: compress the learning notes">:docs/notes.md`.

---

## Phase 0: Repository and remote state

### A template repository

This repo is a **GitHub template repository**: the reusable EKS platform _without_ any application. "Use this
template" creates a new repo with these files (without the Git history); the application goes into that new repo.

- **In the template:** `terraform/` (state bucket, network, EKS, IAM, platform add-ons), the workflows, the scripts.
- **In each project repo:** `apps/` (source code, Dockerfiles), `k8s/apps/` (manifests), the app's CI.
- **Rule:** nothing project-specific is hard-coded. Project, cluster, bucket and repo names all come from variables.
- **Trade-off:** a template is a copy. Later fixes do not flow into projects created earlier (a possible fix later:
  versioned modules referenced by Git tag).
- A template copies **files only**: no history, settings, rulesets, Actions variables or secrets. Hence
  `scripts/github-setup.sh` for every new repo.

### Separate Terraform roots

A **root** is a folder where `terraform init/plan/apply` runs; each has its **own state**.

| Root                   | What it creates                                                       | Providers                   |
| ---------------------- | --------------------------------------------------------------------- | --------------------------- |
| `terraform/bootstrap/` | the S3 bucket for the remote state (its own, local state)             | `aws`                       |
| `terraform/infra/`     | VPC, EKS cluster, node group, IAM, access entries, add-ons, ECR, OIDC | `aws`                       |
| `terraform/platform/`  | what runs _inside_ the cluster (Helm)                                 | `aws`, `helm`, `kubernetes` |
| `terraform/account/`   | the optional cost guardian (phase 7, its own, local state)            | `aws`, `archive`            |

- **The main reason:** the `helm` and `kubernetes` providers must connect to the cluster (endpoint + token). In one
  root they would have to be configured _before_ the cluster exists: chicken and egg.
- **Other benefits:** a smaller blast radius (a Helm mistake cannot destroy the VPC), different lifecycles, faster plans.
- **Why a separate bootstrap:** a root cannot store its state in a bucket it is about to create.
- **Order:** create `bootstrap → infra → platform`, destroy in reverse.

### What never goes into the repo

The repo is **public**: code, full history and Actions logs are visible to everyone.

- `*.tfstate` (every attribute of every resource, sometimes secrets), `*.tfvars` (real values: commit a
  `*.tfvars.example`), `backend.hcl`, `.env`, `*.pem`, `*.key`, kubeconfig, `tfplan` (it can contain secrets).
- **`.terraform.lock.hcl` IS committed:** it pins the exact provider versions and hashes for my machine and CI.
- **One `.gitignore`, in the repo root:** a `.gitignore` applies only to its folder and below
  (found with `git check-ignore -v`, which printed `infra/.gitignore:11`).
- **If a secret is ever committed:** deleting it later is not enough (it stays in the history): **rotate it**.
- **Examples use documentation values only:** `123456789012`, `my-user`, `203.0.113.10`. An explanation example once
  contained the real account ID and e-mail; it stays in the history.
- `.gitkeep`: Git tracks files, not folders; delete it when the folder gets real files.

### GitHub security settings

| Setting                             | Protects against                                                       |
| ----------------------------------- | ---------------------------------------------------------------------- |
| Secret scanning                     | a key already in the repo (scans the full history: detects afterwards) |
| Push protection                     | a key being pushed at all (prevents: more important)                   |
| Dependabot alerts / security fixes  | known vulnerabilities in dependencies                                  |
| `GITHUB_TOKEN` read-only by default | a workflow without a `permissions:` block getting write access         |
| Fork PR approval                    | a stranger's PR running a modified workflow in my repo                 |
| Ruleset on `main`                   | deletion, force push, direct push; required checks, squash only        |

The ruleset has no bypass actors (`current_user_can_bypass: never`): it applies to me too, as the repo admin.

### The bootstrap root

**Flat on purpose, no module.** A module is worth it when it wraps a _unit_ or is reused; the bootstrap is ~6
resources, runs once, and must stay independent: a change in a shared module must never break the base of every state.

**Bucket name:** `<project>-tfstate-<account_id>-<region>`: S3 names are global across _all_ accounts. The
`project_name` validation (3–20 chars) keeps it under 63 characters. `data "aws_caller_identity"` is safe here (the
account ID is the same whoever runs it), unlike an admin list built from it (md 7.6).

| Protection                                  | Against                                                 |
| ------------------------------------------- | ------------------------------------------------------- |
| Versioning (+ old versions expire, 90 days) | a broken or overwritten state; a bucket growing forever |
| Encryption (SSE-S3)                         | reading the state from disk (free; KMS would cost)      |
| Public access block (all four)              | the bucket ever becoming public                         |
| Bucket policy: Deny without HTTPS           | reading the state over an unencrypted connection        |
| `prevent_destroy` + `force_destroy = false` | deleting the bucket with a `terraform destroy`          |

**The bucket policy and the theory:** a **resource-based policy** (md 4.3), so it has `principals`. **Two resource
ARNs** (md 4.2): `…:bucket` (the bucket) and `…:bucket/*` (its objects); without `/*` reading the state file over
HTTP would not be denied. **Explicit Deny wins** (md 4.4). It does not conflict with `block_public_policy`, which only
blocks policies that _allow_ public access.

**Learned from the first plan:**

- A data source is read when all its inputs are known: a policy document that uses an ARN `known after apply` is
  read during apply ("will be read during apply" in the plan is not a resource).
- `tags_all` = the resource's `tags` + the provider's `default_tags`.
- The safe way, also in CI: `terraform plan -out=tfplan`, then `terraform apply tfplan` (exactly what was shown).
- `terraform.tfvars` is loaded automatically, `terraform.tfvars.example` is not.
- Since AWS provider v4, bucket settings are separate resources (`aws_s3_bucket_versioning`, …).
- The bootstrap's local state is its only state: if lost, the bucket must be imported.

---

## Phase 1: Network

The network decides the **network gate** of md 2: can a packet get from A to B at all?

```text
VPC 10.0.0.0/16  (DNS hostnames + DNS support: EKS needs both)
├── Internet Gateway
├── public subnets (1 per AZ, /24) ── 0.0.0.0/0 → IGW         NAT gateways, internet-facing LBs
│                                                              tag kubernetes.io/role/elb = 1
└── private subnets (1 per AZ, /20) ─ 0.0.0.0/0 → NAT (same AZ) nodes and pods
                                                              tags kubernetes.io/role/internal-elb = 1,
                                                                   karpenter.sh/discovery = <cluster>
```

| Decision                                 | Why                                                                                                                                      | md      |
| ---------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- | ------- |
| Nodes in **private** subnets             | not reachable from the internet; outgoing traffic (ECR, AWS APIs) through NAT                                                            | 2       |
| NAT gateway                              | without it private nodes cannot pull images: `ImagePullBackOff` with a **timeout**, not AccessDenied                                     | 2, 14.1 |
| Private subnets **large** (/20)          | with the VPC CNI **every pod** gets a VPC IP                                                                                             | 8.1     |
| Public subnets small (/24)               | only NAT gateways and load balancers live there                                                                                          | –       |
| `role/elb`, `role/internal-elb` tags     | the LB Controller finds the subnets for public / internal load balancers                                                                 | 11.1    |
| `karpenter.sh/discovery` tag             | Karpenter finds the subnets for new nodes (`EC2NodeClass`)                                                                               | 13.4    |
| No `map_public_ip_on_launch`             | an instance launched into a public subnet by mistake still gets no public IP                                                             | –       |
| `az_count = 3`, one NAT per AZ (default) | production pattern; `single_nat_gateway = true` saves 2 NATs (one NAT ≈ 30–35 USD/month + traffic), but one AZ failure cuts every AZ off | –       |

**Switching `single_nat_gateway`** only changes the route targets: the private route tables stay one per AZ in both modes.

**CIDR math:** `cidrsubnet(prefix, newbits, netnum)`. Public: `cidrsubnet(vpc_cidr, 8, i)` → `10.0.0.0/24`, … Private:
`cidrsubnet(vpc_cidr, 4, i + 1)` → `10.0.16.0/20`, …; the `+ 1` keeps them apart (all public subnets fit into `10.0.0.0/20`).

### The S3 backend (infra and platform)

| Setting  | Meaning                      | From                                        |
| -------- | ---------------------------- | ------------------------------------------- |
| `bucket` | which bucket                 | `backend.hcl` (generated by `apply-all.sh`) |
| `key`    | which file in it (`infra/…`) | `versions.tf` (the same in every project)   |
| `region` | the bucket's region          | `backend.hcl`                               |

- **Partial configuration:** no variables are allowed in a `backend` block (it is read before everything else), and
  a hard-coded bucket would put my account ID into a public repo. `init -backend-config=backend.hcl` (CI: flags).
- **`use_lockfile = true`:** a `.tflock` object next to the state while a plan/apply runs (native S3 locking since
  Terraform 1.10, no DynamoDB). Even a `plan` writes it: the read-only CI role needs `*.tflock` write.
- `.terraform.lock.hcl` (Terraform writes it, committed) and `backend.hcl` (bucket and region, git-ignored) have
  nothing in common but the file format.
- **`backend_override.tf`** (git-ignored, from `backend_override.tf.example`): `*_override.tf` files are loaded last
  and replace blocks with the same name, here the backend with `backend "local" {}`. Plans without a state bucket;
  never an apply (the lifecycle: "Lifecycle scripts").

### Variables and module structure

- **No `default` in root variables:** every decision is visible in `terraform.tfvars`; the `.example` shows a new
  project exactly what to decide.
- **No `default` in module variables either:** a module is a contract; a forgotten input fails at `validate`
  instead of silently using a wrong value. _Refined later:_ `optional()` object attributes may default to the neutral
  "nothing extra" value (empty map or set): that is not hidden configuration.
- **Each root has its own tfvars:** `project_name`, `owner`, `region` are repeated on purpose and must match
  (`apply-all.sh` checks it). _Idea:_ a shared `common.tfvars`.
- **An empty plan is a useful check:** `No changes` before any resource exists proves the AWS login and the variables.
- Terraform requires no file names; `main.tf` / `variables.tf` / `outputs.tf` / `versions.tf` is the convention.
  Root `versions.tf`: `~>` (pins a range); module: `>=` (a minimum).
- Run `init/plan/validate` from the root, never inside a module folder. A full address includes the module:
  `module.network.aws_subnet.private["eu-west-1b"]`.

### Terraform patterns from the network module

- **`for_each` on a map with AZ names as keys, not `count`:** removing an item from the middle of a `count` list shifts
  every later index (destroy + create). `{ for i, az in local.azs : az => cidrsubnet(var.vpc_cidr, 4, i + 1) }`.
- **The shared key is the glue:** subnets and route tables loop over the same keys, so
  `aws_route_table.private[each.key]` is "the route table in this subnet's AZ".
- A `for_each` resource is itself a map: another resource can loop over it (`for_each = aws_subnet.public`).
- `for_each` takes a map or a set (`toset(...)`; in a set key == value). Map → list for outputs:
  `[for s in aws_subnet.private : s.id]`.
- **`depends_on` only for hidden dependencies** (the NAT needs the IGW but does not reference it).
- `data "aws_availability_zones"` + `slice(names, 0, var.az_count)`: no hard-coded AZ names.

---

## Phase 2: EKS cluster

Three of the four bridges of md 6: the cluster role (EKS → AWS), the node role + `EC2_LINUX` entry (kubelet →
Kubernetes), access entries (me → Kubernetes). The fourth (ServiceAccount → IAM role) is phase 3.

| Decision                                                                                     | Why                                                                                                           | md        |
| -------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------- | --------- |
| Cluster role and node role **in the EKS module**                                             | they belong to the cluster, created and deleted with it                                                       | 12.2      |
| Access entries **in the root** (`access.tf`)                                                 | who may enter the cluster is a project decision, visible at a glance                                          | 7.6       |
| `bootstrap_cluster_creator_admin_permissions = false` + a **fixed admin list**               | no hidden admin outside the state; not from `aws_caller_identity` (whoever runs Terraform would become admin) | 7.6       |
| `authentication_mode = "API"`                                                                | access entries only, no `aws-auth` ConfigMap (one typo could lock everyone out)                               | 7.5       |
| **No `AmazonEKS_CNI_Policy` on the node role**                                               | the VPC CNI gets its own Pod Identity role (phase 3); the node role has only what the node needs              | 9.6, 12.3 |
| `AmazonEC2ContainerRegistryPullOnly`                                                         | narrower than `ReadOnly`: pull, no listing                                                                    | 8.2       |
| Launch template: IMDSv2 required, **hop limit 1**                                            | pods cannot reach the node role; a broken Pod Identity fails fast instead of silently using the node role     | 6.2, 8.4  |
| Public endpoint only from **my IP** (`0.0.0.0/0` blocked by validation)                      | fully private needs a VPN or bastion; the practical middle ground                                             | 15.1      |
| Control plane logs `api`, `audit`, `authenticator`; log group **before** the cluster, 7 days | the audit log is the last resort in debugging; created by EKS it would "never expire" and survive the destroy | 14.3      |
| `bootstrap_self_managed_addons = false`                                                      | vpc-cni, coredns, kube-proxy as **managed addons** (phase 3), no mix                                          | 9.6       |
| `upgrade_policy = STANDARD`, Kubernetes 1.37                                                 | the newest standard-support version; no automatic move to the more expensive extended support                 | –         |
| System node group: Bottlerocket, `t3.medium`, 2–2–3, on-demand                               | a small fixed group for platform components; Karpenter cannot run on nodes it launches itself                 | 13.4      |

**Bottlerocket vs Amazon Linux 2023:** Bottlerocket is a minimal container OS: no package manager or shell, a
read-only root file system, SELinux enforcing, whole-OS A/B updates, a much smaller attack surface. Debugging goes
through SSM → control container → admin container (off by default). **Two volumes:** `/dev/xvda` is the small OS,
images live on **`/dev/xvdb`**: a `local` picks the device by `ami_type`; resizing the wrong one fails silently.
The `ami_type` architecture must match the instance type (`x86_64` → `t3.*`, `ARM_64` → `t4g.*`).

**Access entries, 401 vs 403 (md 7):** no entry → **401** (check `aws sts get-caller-identity`, then
`aws eks list-access-entries`); too weak a policy or scope → **403** (`kubectl auth whoami`, `kubectl auth can-i --list`).
`AdministratorAccess` in IAM gives **no** rights inside the cluster. EKS creates the `EC2_LINUX` entry for a managed
node group; Karpenter's must be created (phase 5). The admin ARN validation blocks the SSO trap (no
`aws-reserved/sso.amazonaws.com/` path, md 7.6).

### Terraform patterns from phase 2

- **Hidden dependencies:** the cluster and node group reference the role ARN, not the policy attachment: without
  `depends_on` they could start before the policy is attached (and lose it first on destroy).
- **A reference beats `depends_on`:** `aws_eks_access_entry.admin[each.key].principal_arn` instead of `each.value`
  tells Terraform the order. `depends_on` only when there is nothing to reference.
- **`object` variables** group related settings, and their fields can be validated against each other
  (`min_size <= desired_size <= max_size`); `contains([...], value)` checks an allowed list.
- **`for_each` over a map with readable keys** (`worker`, `ecr_pull`, `ssm`): short, stable addresses.
- **Fixed base in the module:** the node policies every node needs are not a tfvars decision. If extras are ever
  needed: `merge(local.base, var.extra)`: extras can be added, the base cannot be removed by mistake.
- **Optional resources:** `for_each` over `{}` = zero instances (named, 0..N); `count = var.x ? 1 : 0` for one thing
  that exists or not.
- `name_prefix` on the launch template (create-before-destroy without a name clash); `version = latest_version` +
  `max_unavailable = 1`: a template change rolls the nodes one by one.

---

## Phase 3: Addons and Pod Identity

The fourth bridge (md 9): a pod gets its own IAM role. The SDK in the pod asks the `eks-pod-identity-agent`
(DaemonSet) → the EKS Auth API checks the **association** (cluster + namespace + ServiceAccount → role) → temporary
credentials for that role.

| Addon                    | Calls AWS?                                      | Gets                                     |
| ------------------------ | ----------------------------------------------- | ---------------------------------------- |
| `eks-pod-identity-agent` | yes, the node role's WorkerNodePolicy is enough | nothing extra                            |
| `vpc-cni` (`aws-node`)   | **yes** (ENIs, IPs)                             | **own role**: `AmazonEKS_CNI_Policy`     |
| `kube-proxy`, `coredns`  | no                                              | –                                        |
| `aws-ebs-csi-driver`     | **yes** (volumes)                               | **own role**: `AmazonEBSCSIDriverPolicy` |
| `metrics-server` (later) | no                                              | –                                        |

**One generic trust policy:** every Pod Identity role trusts `pods.eks.amazonaws.com` with `sts:AssumeRole` +
`sts:TagSession` (session tags: cluster, namespace, ServiceAccount; usable for ABAC). Nothing cluster-specific.

|                                     | IRSA (md 9.2)                                  | Pod Identity (md 9.3)                   |
| ----------------------------------- | ---------------------------------------------- | --------------------------------------- |
| Who decides which pod gets the role | the trust policy (`:sub` = the ServiceAccount) | the **association** (an AWS object)     |
| Trust without a condition           | dangerous: any pod could assume it             | normal: the generic trust is the design |
| Needs                               | an IAM OIDC provider per cluster               | the agent addon                         |
| Works on                            | any Kubernetes with a public issuer, Fargate   | EKS on EC2 only                         |

**The sensitive permission:** `eks:CreatePodIdentityAssociation` (+ `iam:PassRole` on the role): whoever has it can
give any Pod Identity role to any ServiceAccount.

### The order, which a plan cannot show

No CNI exists until the `vpc-cni` addon does (no self-managed addons, no CNI policy on the node role), so:

1. **before the node group** (DaemonSets, "ready" with 0 nodes): pod identity agent, vpc-cni (+ role), kube-proxy;
2. the node group (nodes start with a CNI → `Ready`);
3. **after the node group** (Deployments, need nodes): coredns, aws-ebs-csi-driver (+ role), metrics-server.

Wrong order: nodes `NotReady` and a node group timeout (no CNI), or an addon `DEGRADED` until the Terraform timeout
(nowhere to schedule). `depends_on` sets it, and works **backwards on destroy** too.

| Decision                                                       | Why                                                                                                                                        | md   |
| -------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ | ---- |
| **Pod Identity**, not IRSA                                     | recommended for new EKS: no OIDC provider, generic trust, the binding is an AWS object                                                     | 9.4  |
| **One role per addon**                                         | "a role belongs to an identity, not to a permission": a shared one would let the CNI delete EBS volumes                                    | 12.2 |
| The role through the addon's `pod_identity_association` block  | addon and association are created and deleted together                                                                                     | 9.6  |
| `resolve_conflicts_on_create/update = "OVERWRITE"`             | an existing object with the same name is taken over instead of failing                                                                     | –    |
| Versions: `data "aws_eks_addon_version"`, `most_recent = true` | always fresh, nothing hard-coded goes stale; the plan is the approval point. _Alternative:_ pinned versions (predictable, tracked by hand) | –    |

`kubernetes_version = var.kubernetes_version` in the data source, **not** the cluster attribute: the variable is known
at plan time, so the plan shows the real versions (the bootstrap lesson again).

**ServiceAccount names are fixed by AWS** (`aws-node`, `ebs-csi-controller-sa`): a typo in the association means no
credentials → the SDK falls back to IMDS → hop limit 1 → timeout → no pod IPs → nodes `NotReady`. The plan cannot
catch it: check with `aws eks describe-addon-configuration … --query podIdentityConfiguration`. For my own apps I
choose the name, but the association and `serviceAccountName` must match.

**Patterns:** `dynamic "pod_identity_association"` with `for_each = x == null ? [] : [x]` (the block-level
`count = x ? 1 : 0`); `null` as "not set"; one field links two maps (addon `aws-ebs-csi-driver` → role key `ebs-csi`).
No `flatten` needed while every role has exactly one policy.

**Bash pitfall:** never type a placeholder like `<the version>` into a command: `<` is input redirection.

---

## Phase 4: ECR and GitHub OIDC

An external system gets AWS access without stored keys (md 10): the workflow (`id-token: write`) gets an OIDC token
from GitHub (`sub` = which repo and situation, `aud = sts.amazonaws.com`) → STS checks it against the IAM OIDC
provider and the role's trust policy → temporary credentials for ONE role.

| Role                     | When                              | `sub` suffix in the trust | AWS permissions                                    |
| ------------------------ | --------------------------------- | ------------------------- | -------------------------------------------------- |
| `<project>-gha-plan`     | `terraform plan` on pull requests | `:pull_request`           | `ReadOnlyAccess` + inline: write `*.tflock`        |
| `<project>-gha-apply`    | `terraform apply`, after approval | `:environment:production` | `AdministratorAccess` (no cluster access, phase 6) |
| `<project>-gha-ecr-push` | image builds from `main`          | `:ref:refs/heads/main`    | inline: push only, only the project's repositories |

- **With a GitHub environment the `sub` is the environment**, not the branch. Required reviewers sit on the
  environment, so the admin role can only be used after an approval.
- **Why apply is admin:** least privilege for "create IAM, VPC, EKS…" is very hard to write and maintain. The
  protection is the trust (this repo, this environment, after approval). Stronger later: a permission boundary.
- **Why a separate read-only plan role:** anyone with write access can open a PR, and a PR can change the workflow.
  Trade-off: `ReadOnlyAccess` reads everything in the account; production would narrow it.
- **Both conditions are required:** without `aud` a token meant for another service works; without `sub` **any
  repo on GitHub** could assume the role. A fork gets another `sub` (and no OIDC token by default).
- _Live test 1:_ the `sub` prefix is what GitHub sends (`github_oidc_subject_prefix`), see Live test 1, problem 1.

**Trust document vs permission document:** both come from `data "aws_iam_policy_document"`. Trust: WHO can assume
(`principals`, only `sts:AssumeRoleWithWebIdentity`, `aud`/`sub` conditions). Permission: WHAT and ON WHAT (no
`principals`: the principal is whoever it is attached to).

**Attachment vs inline:** `aws_iam_role_policy_attachment` attaches an existing policy by ARN (AWS or customer
managed); `aws_iam_role_policy` **is** the policy, inside one role. Inline fits narrow, project-specific rights that
belong to one role (`*.tflock`, ECR push).

| ECR setting            | Value                                        | Why                                                                                              |
| ---------------------- | -------------------------------------------- | ------------------------------------------------------------------------------------------------ |
| Name                   | `<project>/<repository>`                     | grouped by project                                                                               |
| `image_tag_mutability` | `IMMUTABLE`                                  | a pushed tag never changes: what runs is traceable to the commit (CI tags with the SHA)          |
| `scan_on_push`         | `true`                                       | basic, free vulnerability scan                                                                   |
| Lifecycle              | untagged after 7 days, at most 30 images     | ECR storage costs money; the `tagStatus = "any"` rule needs the lowest priority (highest number) |
| `force_delete`         | `false` in the example, `true` for test runs | production never loses images by accident; a 1-hour test must be fully destroyable               |
| Repository policy      | none                                         | the nodes pull with the node role in the same account; only another account would need one       |

**The OIDC provider already existed** (one per account): `count = var.create ? 1 : 0` on the resource, the mirror
image on a `data` source, and `one(...[*].arn)` picks the existing one. A looked-up provider is not in my state: my
destroy never deletes it (but its owner could, breaking my CI roles).

**The caller vs the user of a permission (md 4.6):** `iam:PassRole`, `eks:CreatePodIdentityAssociation` are needed by
whoever **assigns** a role (Terraform), not by whoever uses it (the pod). My code uses them, it does not grant them.

**`for_each` keys must be known at plan time, values may be unknown:** a set with an unknown ARN in it fails
("cannot determine the full set of keys"). Fix: a map with static keys, only the value unknown:
`merge({ for arn in var.admins : arn => arn }, { gha-apply = module.github_oidc.role_arns["apply"] })`.

---

## Phase 5: Platform root

Everything that runs inside the cluster, with its AWS rights. Only `validate` / `helm template` work until the
cluster exists: the providers connect to it during `plan`.

| Part             | Form                     | AWS identity                        | Why this form                                                     |
| ---------------- | ------------------------ | ----------------------------------- | ----------------------------------------------------------------- |
| LB Controller    | module                   | Pod Identity, official policy JSON  | a unit: policy + role + association + Helm                        |
| Karpenter        | module with **`count`**  | Pod Identity, 6 policies; node role | one `count = var.enable_karpenter ? 1 : 0` switches 15+ resources |
| gp3 StorageClass | flat file (`storage.tf`) | –                                   | one resource                                                      |
| Gateway          | flat file + local chart  | none: RBAC only                     | two Helm releases, no AWS part                                    |

**How Terraform logs in to the cluster:** `exec` with `aws eks get-token`, the same as `kubectl` (md 7.1): a fresh
15-minute token from the **current** AWS identity. `cluster_ca_certificate` lets Terraform trust the API server.
helm provider 3.x takes `kubernetes = { … }` as an object attribute, the kubernetes provider uses blocks: one `local`
feeds both. kubernetes provider 3.x: always the `_v1` resources. `cluster_name` is a variable, not a copied formula.

### AWS Load Balancer Controller

| Decision                                            | Why                                                                                         | md  |
| --------------------------------------------------- | ------------------------------------------------------------------------------------------- | --- |
| **Customer managed** policy from the official JSON  | long and versioned; downloaded for the chart's **app** version (they move together)         | 4.3 |
| `region` and `vpcId` in the chart values            | the controller would read them from IMDS, but hop limit 1 blocks pods: it would never start | 8.4 |
| No IRSA annotation; `depends_on` the association    | Pod Identity uses the association, and it must exist before the pod starts                  | 9.7 |
| `replicaCount = 2`, `nodeSelector node-role=system` | its webhooks must not be a single point of failure; platform pods on the system nodes       | –   |

**Tag conditions** (md 4.5): `aws:RequestTag/<key>` = the tag a request wants to put on a new resource;
`aws:ResourceTag/<key>` = the tag already on it; `Null … false/true` = present / missing. So the controller may only
change load balancers with its cluster tag, and cannot put that tag on someone else's resource to "adopt" it.

The **LB Controller** watches Services / Ingresses / Gateway objects and creates load balancers; **Karpenter**
watches Pending pods and creates EC2 instances. Independent, built the same way (controller pod, own role, chart).

### Karpenter: own code

_Alternative:_ the `terraform-aws-modules/eks` Karpenter submodule. Own code to learn every piece; the price: compare
the policies with the official template at every upgrade.

- **`node.tf`:** a **separate** node role (another group of nodes = its own identity) and **the `EC2_LINUX` access
  entry, created by me**: without it instances start (and cost money) but never join (kubelet 401). `aws_ec2_tag`
  adds ONE tag (discovery) to the EKS-made cluster SG without taking the resource over.
- **`interruption.tf`:** EventBridge rules (spot interruption, rebalance, state change, AWS Health) → SQS → Karpenter
  drains the node. The **queue policy is resource-based** with a service principal (`events.amazonaws.com`) + a TLS
  Deny; the read right is in the controller's identity policy (one side is enough within one account).
  `message_retention_seconds = 300`: a 2-minute warning is useless later.
- **`controller.tf`:** everything Karpenter creates carries its tags, and the policies allow actions only on those.
  Operators: `StringLike`, `StringEqualsIfExists`, `ForAllValues:StringEquals` + `aws:TagKeys`,
  `aws:RequestedRegion` (for `Describe*`), `iam:PassedToService`. **`iam:PassRole` only on the Karpenter node role**
  (md 4.6): otherwise it could start an instance with any role.
- **Six policies, not one:** a managed policy is at most **6144 characters**, checked only at **apply**
  (`LimitExceeded`), never by validate or plan. Split by responsibility like the official template.
- **Comparing with the official template** found two statements I did not know about: `diff` the statement names
  (`Sid`) of the official CloudFormation file and mine (commands at the end).
- **`helm.tf`:** OCI chart (`oci://public.ecr.aws/karpenter`, no `helm repo add`); `AWS_REGION` in the env (IMDS);
  the controller on the **system** nodes. The chart installs the CRDs; our objects come after it.

**A local Helm chart for CRD objects** (`karpenter-nodes`, `platform-gateway`, later `gitops-apps`):
`kubernetes_manifest` checks the CRD at **plan** time, but the CRD is installed in the same apply, so the first plan
fails. `kubectl_manifest` works but is an extra, non-HashiCorp provider. A local chart is not checked at plan time,
gets its values from Terraform, and is testable with `helm template`.

**A local chart's template change is invisible to Terraform** (live test 2): the helm provider sees a local chart's
change only through a new `version` in `Chart.yaml`, so an edited template planned "no changes". Fix: the SHA-1 of all
the chart's files goes into the values (`chartHash`, unused by the templates): any edit changes the values, so the
plan shows an upgrade. _Alternative:_ bump `version` by hand at every edit: correct, but easy to forget (it was).

| Object         | Question                   | Here                                                                                                            |
| -------------- | -------------------------- | --------------------------------------------------------------------------------------------------------------- |
| `EC2NodeClass` | **How** does a node look?  | Bottlerocket alias, the node role, subnets + SG by discovery tag, IMDSv2 hop 1, encrypted gp3 xvda + xvdb, tags |
| `NodePool`     | **Which** nodes, how many? | amd64, spot + on-demand, c/m/t, generation > 4, `expireAfter 720h`, **limits 16 vCPU / 64 GiB**, consolidation  |

- **`limits` is a cost ceiling:** a broken Deployment cannot launch unlimited EC2; extra pods stay Pending.
- **Consolidation** removes empty or underused nodes; `expireAfter` replaces every node after 30 days (fresh AMIs).
- Label `node-role=apps` (Karpenter) vs `node-role=system` (managed group): the optional stacks select `apps`.
- `ami_alias` allows only Bottlerocket (the block devices assume its two volumes); `@latest` follows releases.
- **Destroy:** deleting a NodePool does not wait for the instances: `teardown.sh` deletes them first and waits.
- Karpenter picks instance **families by requirements**, so new generations (e.g. `t8i.small`) appear by themselves.
- **Spot needs a service-linked role:** the first spot launch in an account needs `AWSServiceRoleForEC2Spot`, and the
  official Karpenter policy may not create it (by design). Without it `CreateFleet` fails with
  `AuthFailure.ServiceLinkedRoleCreationNotPermitted` and Karpenter **silently** launches on-demand (live test 2).
  `apply-all.sh` checks it and offers to create it: account-wide, one-time, free. Not in Terraform: it may already
  exist in an account, and a `destroy` would delete it for everyone.
- **No `nano`, `micro`, `small`** (`karpenter.k8s.aws/instance-size NotIn`): the VPC CNI allows only 4-11 pods on
  them, and the six DaemonSets (aws-node, kube-proxy, ebs-csi-node, pod identity agent, node-exporter, Alloy) take half.
- **Drift:** after a NodePool change Karpenter replaces the nodes that no longer match by itself. A change that old
  nodes still satisfy (e.g. spot preferred, on-demand still allowed) needs `kubectl delete nodeclaims --all`.

**Helm templates are not YAML:** `{{ }}` is rendered before the file becomes YAML. Prettier turned `{{ required … }}`
into `{ { required … } }` (`invalid map key`): `.prettierignore` has `**/charts/*/templates/`. Red underlines in VS
Code are cosmetic; the truth is `helm lint` / `helm template`. `required "msg" .Values.x` is the Helm version of "no
defaults"; a raw string (a backtick-quoted string inside `{{ }}`) prints `{{ }}` literally: the ApplicationSet's own
templates in phase 9.

### Default gp3 StorageClass

The EBS CSI driver creates none, and newer EKS no longer marks `gp2` as default: a PVC without `storageClassName`
stays `Pending` (live test 1, problem 2). `WaitForFirstConsumer` (an EBS volume lives in ONE AZ: create it where the
pod lands), `reclaim_policy = "Delete"` (nothing orphaned; `Retain` for production databases), parameters are
strings (`encrypted = "true"`).

### Gateway API with Envoy Gateway

**Decision:** Envoy Gateway (CNCF) behind an NLB. _Alternative:_ the LB Controller's own Gateway API support (ALB):
fewer parts, newer, AWS-bound. Envoy Gateway shows that **not every controller needs an IAM role**: it has only RBAC;
the LB Controller does the AWS work.

```text
internet → NLB (LB Controller) → Envoy proxy pods (envoy-gateway-system) → HTTPRoutes in labelled namespaces → Services
```

| Object         | Owner      | Says                                                                          |
| -------------- | ---------- | ----------------------------------------------------------------------------- |
| `EnvoyProxy`   | platform   | the proxy Service gets NLB annotations (`external`, target type `ip`, scheme) |
| `GatewayClass` | platform   | class `envoy` is implemented by Envoy Gateway                                 |
| `Gateway`      | platform   | listener HTTP:80, `allowedRoutes` only from labelled namespaces               |
| `HTTPRoute`    | developers | host / path → Service                                                         |

- Only the `Gateway` object is in namespace `gateway`; the proxy runs in `envoy-gateway-system` (corrected after live test 1).
- `nlb-target-type: ip`: straight to pod IPs; `internet-facing` → the public subnets tagged in phase 1.
- **`allowedRoutes: from: Selector`** (label `gateway-access=true`), not `All`: permissions also live in the Gateway
  API objects, not only in RBAC (md 13.6). HTTP only in the template; HTTPS belongs to the project.
- **`depends_on = [module.lb_controller]`:** on destroy the Gateway goes first, so the NLB is deleted.
- **Chart versions differ in format:** LB Controller `3.7.1`, Karpenter `1.15.4`, Envoy Gateway `v1.10.1` (with v):
  a wrong `v` is a "chart not found" at apply time.

---

## Structure and shared modules

The final layout, after one restructure and two refactors (all before the first apply, when moving was free):

```text
terraform/
├── bootstrap/  infra/  platform/  account/    roots (applied)
│     infra/modules/      network, eks, ecr, github-oidc            used by one root only
│     platform/modules/   lb-controller, karpenter, observability, gitops
└── modules/              pod-identity-role, node-role               shared by several roots
apps/  k8s/apps/  scripts/  docs/  .github/
```

- **All roots under `terraform/`:** the bootstrap was once inside `infra/`, but it is an independent root and the base
  of both: siblings, not parent and child. One `terraform/` folder shows where the infrastructure code is.
- **The name is the kind, the place is the scope:** `<root>/modules/` = only that root; `terraform/modules/` = every
  root. _Alternative:_ a `live/` (or `envs/`) + `modules/` layout (Terragrunt style): worth it with many roots or
  environments, a project decision.
- **Moving files:** `mv`, not `git mv` (git-ignored files like tfvars would stay behind); after `git add -A`,
  `git diff --cached -M --stat` shows the renames (detected by content: identical files can be paired "wrong").
- **Backend keys are paths inside the bucket**, not repo folders: they did not change.

### `pod-identity-role` (shared module)

The same five parts (trust, role, customer policies, managed policies, association) were written three times (LB
Controller, Karpenter, EKS addons), and a fourth would come with the first app.

| Decision                  | Chosen                                                         | Alternatives and why not                                                                     |
| ------------------------- | -------------------------------------------------------------- | -------------------------------------------------------------------------------------------- |
| Extract it?               | yes: 3 uses, a 4th coming; it holds real knowledge (the trust) | copies: a trust change in 3+ places                                                          |
| Own or community          | own (learning)                                                 | `terraform-aws-modules/eks-pod-identity` does the same: a sign that it is a real unit        |
| Where                     | `terraform/modules/` (shared by infra and platform)            | inside one root: the other would reach into a sibling's folder                               |
| Nesting                   | one level: root → component module → `pod-identity-role`       | flat composition splits a component in two places; 3+ levels is what to avoid                |
| One role per call         | yes; callers repeat with module-level `for_each`               | a `map(object)` of roles inside: two key levels, `flatten`, more complex for the same result |
| Empty placeholder modules | no: only working code; README "Where to add things" instead    | dead code that promises something and fixes a split before the content is known              |

- **`association`:** one nullable object (`cluster_name`, `namespace`, `service_account`) instead of a bool + three
  inputs: `null` = none, a half-filled one is a type error.
- **`permissions`:** `policies` (a map: keys known at plan time, JSON values may be unknown) and
  `managed_policy_arns` (a set of static ARNs); at least one non-empty (a validation). Two attachment resources:
  merging them would put unknown ARNs into `for_each` keys.
- **The association with `count`:** 0 or 1 by one condition.
- **A hidden bug it found:** the addons got `role_arn` = the role, which does not wait for the **policy attachment**:
  the CNI could start without rights. Fix: `depends_on = [module.addon_role]`. Seeing three uses side by side showed it.
- With a live state, a moved resource needs a `moved {}` block (address rewrite); a **renamed** one is replaced anyway.

**Which type for what:** one thing with named fields → `object`; many of a kind, the caller names them → `map(...)`;
many small records → `map(object)`; many simple values, no names → `set(string)`. Do not make something a
`map(object)` "in case": a module-level `for_each` on the caller side usually solves "more copies".

**Module names vs folder names:** `module "role" { source = "../modules/pod-identity-role" }`: the caller names the
call (like `import Card from './fancy-card'`); the same folder can be called many times.

### `node-role` (shared module)

The node role was almost identical in two places (system nodes, Karpenter nodes). Only two uses, extracted anyway:
the point is that the **policy list must stay in sync** (someone "fixing" a problem by adding the CNI policy in one
place), and a project often adds a third node group (GPU, ARM).

- The 3 base policies (`worker`, `ecr_pull`, `ssm`) are fixed in the module; `extra_policy_arns` (no default) may add
  more; **a validation forbids `AmazonEKS_CNI_Policy`** (md 9.6).
- `access_entry`: a nullable object (`{ cluster_name }` for Karpenter, `null` for the managed group, where EKS makes it).
- Callers use `depends_on = [module.node_role]`: the policies are attached before the first node, and stay until the
  last one is gone.

**Checked, not extracted:** the cluster role, the OIDC roles, Karpenter's SQS (one place each), the chart pattern (same
form, different content), `versions.tf` / backend blocks (no variables allowed), the state bucket security (a later
`secure-bucket` module, when an app root needs buckets).

**Project resources go to their own root** (e.g. `terraform/app/`, own state key): the platform stays untouched, the
app part can be destroyed alone, an app error does not block the platform plan. Cost: one more root and state.

| Folder                | Content                                              | Installed by                 |
| --------------------- | ---------------------------------------------------- | ---------------------------- |
| `terraform/…/charts/` | **platform** objects (NodePool, Gateway, AppProject) | Terraform (`helm_release`)   |
| `k8s/apps/<app>/`     | the **app's** Kubernetes objects                     | Argo CD (phase 9) or by hand |
| `apps/<app>/`         | the app's source code and Dockerfile                 | built by the app's CI        |

---

## Phase 6: CI/CD with GitHub Actions

Every change goes through a pull request, CI checks it, an approved job applies it. No long-lived AWS keys: every job
that needs AWS gets short-lived credentials through OIDC (the three roles of phase 4). The repo is **public**, so its
Actions logs are public too: this shaped many decisions.

```text
1. PULL REQUEST (terraform-pr.yml)                                                   AWS?
   terraform-checks (fmt → init -backend=false → validate, 4 roots) │ helm-charts │ workflow-lint   no
                │ needs: (only for valid code)
   terraform-plan (only if CI_AWS_ENABLED, not a fork, not Dependabot) → gha-plan    read-only
     plan of the infra root → job summary: counts + changed addresses (masked, sanitized)
   Ruleset: 4 required checks (skipped = success), branch up to date, squash only
2. PUSH to main, infra or modules changed (terraform-apply.yml)
   environment production → WAITS for approval → gha-apply → plan → apply (if changes)  admin
3. IMAGES: a project's caller workflow or a manual run → ecr-push.yml → gha-ecr-push   push only
4. DEPENDABOT weekly (Actions SHAs, provider lock files), 7-day cooldown → the same PR checks
```

- **Fail fast, cheap first:** `fmt` (seconds) → `validate` (providers) → `plan` (AWS + state).
- **Independent checks in parallel;** `needs:` only for a real dependency.
- **Apply after merge, behind a human gate;** only `main` may reach the environment.

| Root        | Plan              | Apply                          | Why                                                                |
| ----------- | ----------------- | ------------------------------ | ------------------------------------------------------------------ |
| `bootstrap` | local             | local                          | creates the bucket; local state                                    |
| `infra`     | CI (PR, gha-plan) | CI (main, gha-apply, approval) | AWS APIs only; the FIRST apply is local (it creates the CI roles)  |
| `platform`  | CI validates only | local                          | it needs the Kubernetes API, which accepts only my IP (decision 1) |
| `account`   | CI validates only | local (`cost-guardian.sh`)     | own life cycle, local state                                        |

**The `sub` decides which role a job can get:** the plan job must run `on: pull_request` WITHOUT an environment, the
apply job WITH `environment: production`, ecr-push from `main`. **The real lock on the admin role** is the
environment: only `main` may deploy, a required reviewer, no admin bypass (`github-setup.sh`); any branch could
write `environment: production` into a workflow.

### Decisions

| #   | Decision                                  | Chosen                                                                                                                                     | Alternatives and why not                                                                                                                            |
| --- | ----------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | The platform root and the locked endpoint | platform applied locally, CI only validates it; `gha-apply` has **no** cluster access                                                      | open the endpoint (bigger attack surface); add the runner's IP per job (slow, a failed job leaves it); a self-hosted runner (not for a public repo) |
| 2   | What may appear in a public log           | the full plan to a file only; the summary gets the `Plan:` line + changed addresses, masked and sanitized                                  | the plan in the log or a PR comment (public, permanent); the plan file as an artifact (downloadable); an encrypted artifact (team-sized)            |
| 3   | The git-ignored tfvars in CI              | the whole file in one secret (`INFRA_TFVARS`); the bucket name a secret; region and project name variables                                 | 18 `TF_VAR_*` values to keep in sync; a committed `ci.tfvars` (real values in public)                                                               |
| 4   | What exactly is approved                  | plan + apply in the approved job; the reviewed plan is the PR's                                                                            | plan file as artifact → apply (exact, but the file is sensitive)                                                                                    |
| 5   | Lock for the read-only plan               | `*.tflock` write only; `-lock-timeout=5m`                                                                                                  | –                                                                                                                                                   |
| 6   | Fork and Dependabot PRs                   | the AWS plan job is skipped (no OIDC token / no secrets for them)                                                                          | never `pull_request_target` with a checkout of the PR's code: untrusted code with the repo's secrets                                                |
| 7   | Repository vs environment secrets         | plan, ecr-push: repository secrets (configuration, not credentials; an environment would change the `sub`); apply: environment secrets     | zizmor's `secrets-outside-env` is ignored on exactly those lines, with the reason                                                                   |
| 8   | ECR push                                  | reusable (`workflow_call`) + manual; tag = commit SHA; existing tag → skip; input checked by regex before checkout; login with the AWS CLI | a full workflow per app; `latest`; failing on re-runs; no input check (path or shell injection)                                                     |

**Masking details:** GitHub masks a secret only as the **exact whole string**: the IP inside `["1.2.3.4/32"]` would not
be masked, so the job masks every IPv4 and e-mail of the tfvars one by one, and the account ID twice. **Resource
addresses are sensitive too** (`…admin["arn:aws:iam::<account>:user/<e-mail>"]`): the summary goes through a `sanitize`.

**Trap for projects:** a PR that only changes `k8s/` builds no image; the manifest must point to the SHA of the commit
where `apps/<app>/` last changed. With GitOps the project's CI writes the tag into the manifest (phase 9).

### Workflow security baseline

| Rule                                  | How                                                           | Why                                                                                        |
| ------------------------------------- | ------------------------------------------------------------- | ------------------------------------------------------------------------------------------ |
| Least privilege token                 | `permissions: {}` on top, each job lists what it needs        | the default token can write to the repo                                                    |
| OIDC only where needed                | `id-token: write` on the AWS jobs only                        | the token is the key to the role                                                           |
| Pinned actions                        | `owner/action@<commit SHA> # vX.Y.Z`, Dependabot updates both | a tag can be moved to malicious code (an annotated tag has its own SHA: take the commit's) |
| No credentials left behind            | `actions/checkout` with `persist-credentials: false`          | the token would stay in `.git/config`                                                      |
| No template injection                 | `${{ }}` through `env:`, never straight into `run:`           | a branch name or input could become shell code                                             |
| Pinned runner, timeouts               | `ubuntu-24.04`, `timeout-minutes` everywhere                  | `latest` switches by itself; the default timeout is 6 hours                                |
| Concurrency                           | PRs: cancel the old run; apply: **never cancel**              | a cancelled apply leaves half-created resources and a stuck lock                           |
| No `paths:` filter on required checks | the PR workflow runs on every PR                              | a required check that never starts blocks the PR forever                                   |
| Linters                               | actionlint (syntax, shellcheck of `run:`), zizmor (security)  | mistakes found before they run                                                             |

**zizmor:** personas `regular` (CI) / `pedantic` / `auditor`; "N suppressed" = hidden by the persona, "N ignored" =
accepted with `# zizmor: ignore[<audit>]` on that one line (the reason in a comment). Online audits need a token.

**Helm charts in CI:** our charts get every value from Terraform (`values.yaml` empty, `required`), so CI needs test
values: **`ci/*-values.yaml` in each chart** (the `chart-testing` convention; `.helmignore` keeps them out of the
release). Not `--set` in the workflow (far from the chart), not defaults (the `required` protection would be lost).

**Dependabot:** `github-actions` + `terraform` (all roots), one grouped PR per ecosystem, weekly, `cooldown: 7 days`
for version updates (a hijacked release is usually pulled within days); security updates come at once. **Not covered,
check by hand:** the Helm chart versions (in tfvars) and the actionlint image digest.

**Repository settings as an idempotent script** (`github-setup.sh`): one command, safe to run again. _Alternative:_
the Terraform `github` provider: real IaC with drift detection, but an admin GitHub token and secrets in the state.
`integration_id: 15368` binds a required check to the GitHub Actions app (nothing else can paint it green); 0 required
approvals (you cannot approve your own PR in a solo repo). Proven live: a merge commit and a direct push were refused.

**Traps:** `gh pr checks` right after a push: "no checks reported" → `sleep 15 && gh pr checks --watch`. New major
versions of actions may rename inputs (actionlint checks them).

**Next steps (a project decision):** image signing / SBOM, Trivy in CI, nightly drift detection, tflint / checkov,
encrypted plan artifacts for team review.

### Checklist: CI/CD for infrastructure as code

- **Identity:** no long-lived keys; one role per situation; exact `aud` + `sub`; a read-only role for PRs (only the
  lock as extra); the apply role behind a human gate; no right that is not used.
- **Secrets and public logs:** credentials never in the repo; configuration may be a secret just to keep it out of
  logs; mask, sanitize, never upload the plan file; documentation values in examples.
- **State:** remote, locked; who may read / write / only lock; one apply at a time (never cancel); the first apply is local.
- **The change:** cheap checks first; a plan on every PR; apply after merge and approval; resources outside the state
  (Karpenter nodes, controller-made load balancers) need their own cleanup.
- **Supply chain:** actions pinned to SHAs, images to digests; a cooldown; untrusted input never becomes code.
- **Reliability:** timeouts; required checks always start; idempotent re-runs; a summary with `if: always()`.
- **Repeatability:** settings as code or an idempotent script; the same tool versions locally and in CI.

---

## Lifecycle scripts

What must be done in the same order every time, or in every new repo, is a script, not a list of manual steps.

```text
new repo ─► github-setup.sh ─► tfvars ─► apply-all.sh ────────────────────────► smoke-test.sh ─► teardown.sh
                                          bootstrap → backend.hcl, override off   tests 1-8        CI off, Argo CD apps,
                                          infra (~20 min) → github-ci-secrets.sh                   namespaces, Karpenter,
                                          platform                                                 Gateway, platform, infra,
cost-guardian.sh apply / test / destroy: its own life cycle (months), outside these                bucket, override back
```

| Decision                   | Chosen                                                                                                        | Alternatives and why not                                                                                               |
| -------------------------- | ------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------- |
| Shared code                | `scripts/lib/common.sh`, loaded with `source`                                                                 | helpers copied into every script                                                                                       |
| Strict mode                | `set -euo pipefail` (in `common.sh`)                                                                          | a failed command silently ignored, a half-done run                                                                     |
| Approval in `apply-all.sh` | per root: plan to a file → shown → `y/N` → apply exactly that plan                                            | `-auto-approve`; Enter alone means NO                                                                                  |
| Approval in `teardown.sh`  | ONCE: type the project name; then it runs alone (~20-25 min)                                                  | a question per step                                                                                                    |
| Re-runs                    | every script can be started again after a failure                                                             | –                                                                                                                      |
| `backend.hcl`              | generated from the bootstrap output                                                                           | copied by hand (derived data, typos)                                                                                   |
| CI at teardown             | secrets deleted, `CI_AWS_ENABLED=false`                                                                       | kept: they would point to roles and a bucket that do not exist                                                         |
| Smoke test Karpenter       | on by default, `--skip-karpenter`                                                                             | off by default: an untested main part                                                                                  |
| Cost warning               | `cost-estimate.sh`: line by line from the tfvars switches, prices from the bill of live test 2                | one number for every setting (`COST_PER_HOUR_USD`, live test 1): too low with the optional stacks, too high with 1 NAT |
| Cost guardian reminder     | `apply-all.sh` warns if it is not installed, `teardown.sh` says it still runs (local state checked with `jq`) | stop without it (it is optional); ask AWS (depends on toggles, more rights)                                            |

**The backend override lifecycle:** no remote state (fresh clone, after a teardown) → the override is active, only
`validate` and plans. `apply-all.sh`: bootstrap → override deleted → `backend.hcl` generated → `init -reconfigure`.
It **stops** if a local `terraform.tfstate` has resources (something was applied in local mode). `teardown.sh` copies
the override back; `backend.hcl` may stay (the bucket name is deterministic). **Never apply in local mode:** the real
state is in S3. After a teardown, before a local plan: `init -reconfigure`.

### The teardown order: delete what a controller created while it still runs

| Step | What                                                                                                     | Why here                                                                                                                |
| ---- | -------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------- |
| 1    | GitHub CI off                                                                                            | no CI run against a disappearing environment                                                                            |
| 2    | Argo CD applications (phase 9; stuck ones: finalizers removed after 3 min), then every project namespace | Argo CD would recreate the namespaces; PVCs (EBS CSI) and load balancers (LB Controller) go while their controllers run |
| 3    | Karpenter NodePools, wait for the instances                                                              | not in the state                                                                                                        |
| 4    | Gateways, wait for the NLB AND its security groups                                                       | the controller deletes the SGs a little after the NLB (live test 1, problem 3)                                          |
| 5    | `terraform destroy` platform                                                                             | the LB Controller goes only now; `monitoring` and `argocd` namespaces with it                                           |
| 6    | leftover check: LBs, instances, volumes (waits for `deleting`), LB Controller SGs                        | they would block the VPC delete: stop with a clear message                                                              |
| 7–8  | `destroy` infra; the state bucket                                                                        | –                                                                                                                       |
| 9–10 | local files; report what still costs money                                                               | the tagging API lags: exact checks by type first                                                                        |

**The state bucket and `prevent_destroy`:** it cannot take a variable, and the code must not be edited. An **override
file can change lifecycle arguments**, so the script writes a temporary `zz_teardown_override.tf` (`force_destroy =
true`, `prevent_destroy = false`), applies it to the bucket, destroys, removes the file (a `trap` also on failure).

**The smoke test** proves a working platform without any project: traffic through the Gateway (HTTP 200), the
`allowedRoutes` isolation (`Accepted=False`), a PVC on the default StorageClass, a Karpenter node, access (cluster
admin yes, a ServiceAccount without RBAC no), `kubectl top nodes`, and with the toggles: observability (7) and GitOps
(8). Temporary namespaces, deleted by a `trap`; images pinned by digest; `.example` is a reserved test domain.

**How CI gets the git-ignored tfvars:** `github-setup.sh` sets two **variables** (region, project: readable),
`github-ci-secrets.sh` the whole file as a **secret** (write-only) + a SHA-256 of it; a job writes it back to a file on
its runner. A secret is a copy: after a local tfvars change, run `github-ci-secrets.sh` again (`apply-all.sh` warns).

**"Approval" means three things on GitHub:** a PR review (another person; 0 required in a solo repo), the merge
(whoever merges, after the checks), the environment approval (the apply job waits). A comment-only PR tests the path
(OIDC, roles, secrets, approval) without a change.

**`workflow_dispatch` vs `workflow_call`:** a manual button with a form, or the workflow as a function another
workflow calls (`uses:` + `with:` + `secrets: inherit`; a called workflow sees no secrets unless passed). Both read
`inputs.app`.

| Bash construct                        | Meaning                                                             |
| ------------------------------------- | ------------------------------------------------------------------- |
| `set -euo pipefail`                   | stop on error, unset variable, failing pipe                         |
| `source file`, `"${BASH_SOURCE[0]}"`  | run in THIS shell (functions stay); the path of the current script  |
| `trap cleanup EXIT`                   | run `cleanup` at the end, also after an error or Ctrl+C             |
| `"${@:2}"`                            | every argument from the 2nd                                         |
| `[[ " $list " == *" $x "* ]]`         | is `$x` a word of `$list`                                           |
| `<<< "$var"`, `<< 'EOF'`              | a variable as stdin; a heredoc without expansion                    |
| `if …; then …; fi` vs `a && b \|\| c` | `c` would also run when `b` fails (shellcheck SC2015)               |
| `shopt -s nullglob`                   | a glob without a match becomes empty                                |
| `cmd \|\| true` in `$( )`             | a failing lookup does not stop a `set -e` script (smoke tests 7, 8) |

---

## A shared AWS account

The account is not mine alone: a member account of an AWS Organization, with more than a dozen IAM users; I work in my
own region. **Design principle:** the template must work in an own account AND in a shared one.

| Shared even with separate regions | How the template handles it                                                    |
| --------------------------------- | ------------------------------------------------------------------------------ |
| IAM (global names)                | every name starts with `<project_name>`                                        |
| the GitHub OIDC provider (one)    | `create_github_oidc_provider = false`: looked up, never deleted by our destroy |
| S3 bucket names (global)          | `<project>-tfstate-<account>-<region>`                                         |
| quotas (e.g. 5 Elastic IPs)       | `apply-all.sh` checks the free Elastic IPs before the apply                    |
| the bill                          | `Owner` tag on everything; cost data by region (phase 7: `cost_scope`)         |
| "which resource is whose?"        | leftover checks filter by `Project` AND `Owner`                                |

| Decision                        | Chosen                                                                     | Alternatives and why not                                                  |
| ------------------------------- | -------------------------------------------------------------------------- | ------------------------------------------------------------------------- |
| Who owns a resource             | `owner` variable (a short handle, validated: no e-mail) → `Owner` tag      | `Project` alone (names can clash); an e-mail (personal data in every tag) |
| Tags on what controllers create | `resource_tags = {Project, Owner}` passed to every controller              | `default_tags` only: they never reach what a controller creates           |
| Elastic IPs                     | free = quota − used + ours; stop if fewer than the NATs need               | no check: the apply fails after ~10 minutes, half-built                   |
| The CI copy of the tfvars       | a SHA-256 stored in GitHub; `apply-all.sh` warns if the local file differs | upload on every run (CI updates should be deliberate)                     |

**Who tags what:** Terraform → provider `default_tags`; LB Controller → Helm `defaultTags`; Karpenter →
`EC2NodeClass.spec.tags`; EBS CSI → addon config `controller.extraVolumeTags`; the managed node group → launch
template `tag_specifications` (instance, volume) (live test 1, problem 4). `helm show values … | grep defaultTags`
and `aws eks describe-addon-configuration` show whether a setting exists before any apply.

**Checked read-only before the first run:** the IAM policy simulator for every action the roots need (all allowed),
`run-instances --dry-run` for the instance types, the region empty. _Lesson of phase 7:_ the simulator does not see
everything (cost allocation tags, Bedrock): a real read call decides.

---

## Live test 1 (2026-12-14)

The whole lifecycle in AWS in one day: `apply-all.sh` (bootstrap 6, infra 54 in 13m23s, platform 39; ~18 minutes in
total) → CI plan and apply → `smoke-test.sh` → `teardown.sh` (21m42s). Logged with `script -a` (outside the repo).
About 1.3 hours of running resources cost **0.60 USD** (Cost Explorer), two thirds of it the 3 NAT gateways.

### Problem 1: the CI could not assume its role (GitHub's immutable OIDC subject)

- **Symptom:** `Not authorized to perform sts:AssumeRoleWithWebIdentity`, 12 retries.
- **Checked:** the trust policy (`aws iam get-role`), the provider audience, the repo's subject format
  (`gh api repos/<owner>/<repo>/actions/oidc/customization/sub`).
- **Cause:** `use_immutable_subject: true` (the default for new repos): the `sub` is
  `repo:<owner>@<id>/<repo>@<id>:pull_request`; `StringEquals` refused it. The ids never repeat, so a new repo with an
  old name cannot get in: the security reason.
- **Fix:** `github_oidc_subject_prefix` = exactly what GitHub sends; the module adds the situation; `apply-all.sh`
  compares it with the `gh api` answer.
- **Lesson:** a value the OTHER side decides is checked against the source, not assumed. One variable for one fact.

### Problem 2: a PVC stayed `Pending` ("no storage class is set")

- **Cause:** the default gp3 StorageClass was planned and documented, `storage.tf` existed, but empty. Older EKS
  marked `gp2` as default, so it never showed; newer EKS does not.
- **Fix:** `kubernetes_storage_class_v1 "gp3"` with the default annotation. Kubernetes assigns a default that appears
  later to PVCs still waiting (retroactive default, since 1.28).
- **Lesson:** documentation can claim what the code does not do; only a run proves it. A test that uses the DEFAULT
  found it.

### Problem 3: the VPC delete waited for two security groups

- **Cause:** the LB Controller deletes its security groups (the NLB's and the shared `k8s-traffic-<cluster>` one) a
  little AFTER the NLB; the platform destroy removed the controller before that.
- **Fix:** `teardown.sh` deletes the Gateways while the controller runs (not the Service: Envoy would recreate it) and
  waits for the load balancers and every SG tagged `elbv2.k8s.aws/cluster=<cluster>`; leftovers are deleted in step 6.
  Load balancers are found with `elbv2 describe-load-balancers` + `describe-tags`: the tagging API lists deleted
  resources for minutes, a wait loop on it never ends.
- **Lesson:** "delete what a controller created while it runs" includes what it deletes LAST. Wait for the result.

### Problem 4: the system nodes had no `Project` / `Owner` tag

- **Cause:** the launch template got `default_tags`, but what the node group launches from it gets only the
  `tag_specifications`. **Fix:** `tag_specifications` for instance and volume; the report also searches by
  `eks:cluster-name`. Not dangerous: tags are for finding and billing, the destroy works from the state.

**Small findings:** the CI summary printed an empty block for `No changes` (fixed); a platform-only PR starts no apply
workflow (it watches infra); Cost Explorer marks the whole current month `Estimated` until it closes: a day's numbers
are final when they stop changing.

### Working in the terminal: lessons

| What happened                                                                                                                           | Lesson                                                                                                           |
| --------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| `script -a log` pasted together with the next command: only `script` started; hours later `exit` ran the "lost" line in the outer shell | `script` starts a NEW shell: type it alone. Dangerous with `apply-all.sh` / `teardown.sh` (the `[y/N]` saved it) |
| a folder copied in the IDE with "replace": the other scripts were gone                                                                  | "replace" replaces the folder, "merge" the files; `git ls-files --deleted -z \| xargs -0 git restore --`         |
| after `unzip` the commit showed `mode change 100755 => 100644`                                                                          | zips can lose the executable bit: `chmod +x`, check `git diff --summary`                                         |
| a file opened and saved in the editor: hundreds of changed lines                                                                        | Prettier formats on save (tables aligned, `*` → `_`): copy files with `cp`, compare `git diff --stat`            |
| `terraform fmt -check` failed on a new file                                                                                             | `fmt` aligns `=` only within a group of one-line attributes: let `terraform fmt` decide                          |
| a filtered command printed nothing                                                                                                      | an empty grep is not "nothing happened": run it unfiltered, with `2>&1 \| tail`                                  |
| `aws …` errors invisible behind a pipe                                                                                                  | stderr does not go through the pipe: `2>&1`                                                                      |
| `helm template t …` gave other Service names than the real release                                                                      | names come from the release name: render with the real one (`argo-cd` → `argo-cd-argocd-server`)                 |
| pip refused to install boto3 (`externally-managed-environment`)                                                                         | a venv outside the repo: `python3 -m venv ~/.venvs/aws`                                                          |
| shellcheck SC2317 locally, SC2329 in the code                                                                                           | `apt` gives an old version (0.9); `snap` gives the current one; the codes were renamed                           |

---

## The order of the next phases, and metrics-server

| Phase | What                                                     | Why here                                                               |
| ----- | -------------------------------------------------------- | ---------------------------------------------------------------------- |
| 7     | cost guardian (own root, `terraform/account/`)           | a safety net for every later live test; the next phases cost more      |
| 8     | observability (`enable_observability`)                   | you SEE the cluster, also the GitOps phase                             |
| 9     | GitOps (`enable_gitops`): Argo CD for the project's apps | the platform stays in Terraform; the closest to a project, so the last |

_Alternative:_ "everything GitOps" (Argo CD installs the platform too): the platform would be half Terraform, half
Argo CD. Every toggle defaults to `false` and is tested in both states. **An MCP server** (an assistant's read-only
tools for the cluster and the costs) is not part of the template: maybe a small separate repo later.

**metrics-server: always on, no toggle.** **Karpenter does not use metrics:** it reacts to Pending pods by their
**requests**, and consolidation counts requests too. **The HPA does:** a CPU/memory HPA, `kubectl top` and the VPA
read the resource metrics API served by metrics-server (custom metrics need Prometheus + an adapter, or KEDA).

| Decision     | Chosen                                       | Alternatives and why not                                               |
| ------------ | -------------------------------------------- | ---------------------------------------------------------------------- |
| Toggle       | always on                                    | behind `enable_observability`: an HPA would silently not scale         |
| Installation | EKS addon, after the node group              | a Helm chart: one more release to keep up to date                      |
| IAM          | none                                         | it reads only the kubelets                                             |
| Test         | smoke test 6: `kubectl top nodes` has values | the addon status: `ACTIVE` does not prove that the metrics API answers |

---

## Phase 7: cost guardian (terraform/account/)

A safety net for the money, separate from the environment: it must warn exactly when the environment is gone, or
should be. Set up once with `scripts/cost-guardian.sh`; `apply-all.sh` and `teardown.sh` only remind about it.

```text
terraform/account/            its own root, LOCAL state (like the bootstrap)
├── main.tf                   cost_scope, tag activation, the SNS topic + e-mail subscription (for the Lambdas)
├── budget.tf                 1. AWS Budgets: monthly limit
├── anomaly.tf                2. Cost Anomaly Detection
├── leftover.tf               3. hourly leftover check   ─┐
├── ai_summary.tf             4. weekly AI cost summary  ─┴─► modules/scheduled-lambda: function + its role + log
└── lambda/*.py               the two functions (Python, boto3 only)          group + schedule + scheduler role
```

**Checked before writing any code:** `aws ce list-cost-allocation-tags` → `Linked account doesn't have access to cost
allocation tags`, while the policy simulator said `allowed` for the same area (it sees IAM + SCPs only, not what a
service allows a member account). Bedrock listed many Claude profiles, but the newest answered `not available for
this account` to a real call; Haiku 4.5 and Sonnet 4.6 worked. **Lesson:** a simulator's `allowed` and a listed model
are both "may be possible"; only the real call decides (md 18.4, 18.5).

### `cost_scope`: one switch for an own account and a shared account

The only difference: can the account activate cost allocation tags? An own account and an Organization's management
account can, a member account cannot.

| Part (reads billing data) | `"tag"` (own account)                               | `"region"` (member account)                                |
| ------------------------- | --------------------------------------------------- | ---------------------------------------------------------- |
| tag activation            | `aws_ce_cost_allocation_tag` for `Project`, `Owner` | none                                                       |
| budget                    | `TagKeyValue = "user:Project$<project>"`            | `Region = <region>`                                        |
| anomaly monitor           | `CUSTOM`, the `Project` tag                         | `DIMENSIONAL` / `SERVICE` = the whole account: keep it off |
| AI summary                | Cost Explorer filter on the tag                     | filter on the region                                       |

- **One switch, not one per part:** the reason is the account. Separate switches could disagree unnoticed.
- The **leftover check** needs no activation: it reads the tags of RUNNING resources. Only COST data needs it.
- A tag can be activated only after it appeared in the billing data (up to a day), and counts from then on.
- **`"region"` is an approximation:** the day after the test, a 0.0004 USD `AWS Payment Cryptography` line appeared in
  "my" region: someone else's. Only the tag is exact.
- `user:Project$<project>`: `user:` = our tag (AWS ones start with `aws:`), `$` separates key and value (`$$` in HCL).

### Decisions

| Decision              | Chosen                                                                                                                                                    | Alternatives and why not                                                                                         |
| --------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| Where                 | a separate root                                                                                                                                           | in `infra`: the teardown would delete the guardian with what it guards                                           |
| State                 | local, git-ignored                                                                                                                                        | the state bucket: the teardown deletes it; a second permanent bucket: more to create and pay for                 |
| How it is run         | `cost-guardian.sh plan / apply / test / destroy`                                                                                                          | inside `apply-all.sh` / `teardown.sh`: a different life cycle (months, not hours)                                |
| Toggles               | one per part (budget, anomaly, leftover, AI summary)                                                                                                      | one switch: in a shared account some parts do not work or make no sense                                          |
| Anomaly detection     | `"tag"`: a project monitor; `"region"`: off                                                                                                               | account-wide in a shared account: everyone's anomalies (**alert fatigue**), and it takes the account's only slot |
| Leftover check        | Lambda + EventBridge Scheduler, hourly, by `Project` + `Owner`                                                                                            | a scheduled GitHub workflow: the teardown switches CI off, so it would not run when needed                       |
| What "leftover" means | a cluster older than `leftover_max_hours`, OR billed resources without a cluster for 60+ minutes                                                          | any billed resource: `apply-all.sh` creates the NATs before the cluster (a false alarm)                          |
| Alert channel         | Lambdas → SNS → e-mail; budget and anomaly: their own e-mail subscribers                                                                                  | SNS for everything: a topic policy for Budgets and Cost Explorer (resource-based, md 18.3)                       |
| AI summary            | numbers from Cost Explorer (1 request / week), the model only writes the text; the real table is in the mail                                              | the model computes: wrong numbers would go unnoticed                                                             |
| Model                 | `eu.anthropic.claude-haiku-4-5-20251001-v1:0` (callable, cheap, EU profile)                                                                               | the newest: not available for this account                                                                       |
| Bedrock permission    | `bedrock:InvokeModel` on the profile AND the model behind it (`foundation-model/*` region)                                                                | `bedrock:*` on `*`                                                                                               |
| Roles                 | two per function (module `scheduled-lambda`): the function's, the scheduler's (`lambda:InvokeFunction` on one function, `aws:SourceAccount` in its trust) | one role: the scheduler would get every right of the function (md 18.1, 18.2: confused deputy)                   |
| Log group             | created by Terraform, 14 days                                                                                                                             | created by Lambda: "never expire", survives the destroy                                                          |
| Runtime               | Python 3.13, arm64, one file, boto3 only                                                                                                                  | dependencies: a build step and a layer for nothing                                                               |

**How the parts work (the details go to `docs/guides/infrastructure/11-cost-guardian.md`):**

- **Budget `ACTUAL` vs `FORECASTED`:** what was spent so far vs where the month ends at this pace (e.g. limit 20 USD,
  day 3, 6 USD spent: actual 30 %, forecast ~60 USD → the 100 % alert on day 3). The forecast needs ~5 weeks of history.
- **Anomaly monitor + subscription:** the monitor says WHAT is watched, the subscription WHO gets it, WHEN (`DAILY` by
  e-mail; `IMMEDIATE` only via SNS) and from what size (≥ 5 USD impact).
- **`need_topic`:** a derived switch: the SNS topic exists only if a Lambda is on (`count`, then `alerts[0]`).
- **The e-mail subscription** stays `PendingConfirmation` until the link in the mail is clicked (nobody may subscribe a
  stranger's address). Every destroy removes it: the next apply needs a new confirmation.
- **`archive_file`** zips the `.py` into a git-ignored `.build/`; `source_code_hash` makes a code change visible.
- 8 resources per function × 2 + SNS 2 + budget 1 = the 19 of the plan.

**Tested live (2026-12-15):** `DRY_RUN=1` runs of both functions (real read calls, mail printed), apply (19), the
subscription confirmed, `cost-guardian.sh test` (both functions 200, both mails), destroy (nothing left). The AI mail
had the real table and a Bedrock error in place of the text: `Model use case details have not been submitted` (the
one-time, account-wide Anthropic use case form, md 18.4; not filled). **The design paid off:** a model error cost only
the text, not the numbers.

**What it costs while it runs** (no environment): inside the free tiers, except one Cost Explorer request a week
(about 0.05 USD a month) and a fraction of a cent of model use. Kept running, it protects exactly when the
environment is (or should be) gone.

---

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
| Node agents' priority       | `priorityClassName: system-node-critical` for node-exporter and Alloy: on a full node they evict an app pod (Karpenter reschedules it) | the default priority: Alloy stayed `Pending` ("Too many pods") on a node launched before the DaemonSet existed (live test 2)                                                               |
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

**A Terraform output of a sensitive value must be `sensitive = true` too**, or Terraform stops ("Output refers to
sensitive values"): it protects against printing secrets by accident.

---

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

| Decision                    | Chosen                                                                                                                                                 | Alternatives and why not                                                                                                                                                                                                  |
| --------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Toggle                      | `enable_gitops`, default `false`; the validation demands `enable_karpenter = true`                                                                     | always on: 5 more pods in every test run                                                                                                                                                                                  |
| What Argo CD manages        | only the project's applications                                                                                                                        | "everything GitOps" (the platform too): the platform would be half Terraform, half Argo CD (decided before phase 7)                                                                                                       |
| Installation                | chart `argo/argo-cd` 10.20.12 (Argo CD v3.6.6): controller, server, repo-server, redis, applicationset controller                                      | with Dex (SSO) and notifications: two more pods that a test cluster does not use                                                                                                                                          |
| Where it runs               | Karpenter nodes (`global.nodeSelector: node-role: apps`)                                                                                               | the system nodes: no room (17 pods per t3.medium)                                                                                                                                                                         |
| UI access                   | `kubectl port-forward` to the Service (plain HTTP inside the cluster: `server.insecure`)                                                               | an HTTPRoute on the public Gateway: an admin UI on the internet; without `server.insecure`: a self-signed certificate warning on every port-forward                                                                       |
| Admin password              | Argo CD generates it (`argocd-initial-admin-secret`); the output is the command that reads it                                                          | `random_password` in Terraform (like Grafana): it would be in the Terraform state, and Argo CD wants a bcrypt hash                                                                                                        |
| How apps are defined        | an **ApplicationSet** (git directory generator): one Application per folder of `k8s/apps/`, made by the platform                                       | "app of apps" (a root Application reading Application YAMLs from git): every YAML chooses its own `project:`, and `project: default` may deploy anything anywhere, `kube-system` too. A one-line bypass of the AppProject |
| What an app may do          | AppProject `project`: only from the project's repo, into any namespace EXCEPT the platform's (deny list); of the cluster-wide objects only `Namespace` | the `default` project: no limits. No cluster-wide objects at all: `CreateNamespace` is a sync task too, every app failed with `resource :Namespace is not permitted in project` (live test 2)                             |
| Platform namespaces         | a ValidatingAdmissionPolicy (`namespace-guard.yaml`): no ServiceAccount of the `argocd` namespace may create, change or delete one                     | the AppProject alone: for cluster-wide objects Argo CD checks only the KIND, so a `monitoring` Namespace manifest would take over `monitoring`, and `prune` would delete it later                                         |
| Namespaces                  | Argo CD creates them (`CreateNamespace`), the folder name, labeled `gateway-access: "true"`                                                            | Terraform creates them: "a new folder = a new app" would need a Terraform change. Without the label: no app could ever be public. The label is only the permission: without an HTTPRoute nothing is public                |
| Sync                        | automatic, `prune` + `selfHeal`                                                                                                                        | manual sync: not really GitOps; without `prune`, an app removed from git keeps running                                                                                                                                    |
| Repo                        | public, `https://`, no credentials (the validation checks the `https://`)                                                                              | a private repo: a deploy key or a GitHub App in an Argo CD repository Secret: a later step                                                                                                                                |
| New image versions          | not in the platform: the project's CI writes the image tag (the commit SHA) into the manifests                                                         | Argo CD Image Updater: one more component; `latest`: git does not change, Argo CD sees nothing, no rollback                                                                                                               |
| AppProject + ApplicationSet | a local chart (`charts/gitops-apps`, `ci/test-values.yaml` for the CI)                                                                                 | `kubernetes_manifest`: it checks the CRDs at plan time, but they only come with the Argo CD release in the same apply (the same reason as `karpenter-nodes`)                                                              |
| Deletion finalizer          | `resources-finalizer.argocd.argoproj.io` (the Argo CD 3 name): deleting an Application deletes what it deployed                                        | the pre-3 name `resources-finalizer.argoproj.io` (still in most guides): Argo CD 3 ignores it silently, the Application stays "Deleting" forever (live test 2)                                                            |
| Teardown                    | step 2 deletes the ApplicationSets and Applications FIRST (and waits up to 3 minutes, then removes stuck finalizers), then the namespaces              | namespaces first: `selfHeal` recreates them, and after step 5 the Applications' finalizer could never be removed: the `argocd` namespace would hang                                                                       |
| Smoke test                  | test 8, only if the `argocd` namespace exists: `/healthz` of the server, and the ApplicationSet's `ErrorOccurred = False` (it read the repo)           | only the pods: a wrong or private repo URL would not show up                                                                                                                                                              |

**Two lists that must stay the same:** `KEEP_NAMESPACES` in `scripts/teardown.sh` and `platform_namespaces` in
`terraform/platform/modules/gitops/apps.tf` (+ `argocd`). A new platform namespace goes into both. A project's own
namespaces outside Argo CD (e.g. `external-secrets`) go into `gitops.extra_denied_namespaces` (added after the
second project), and into the project's `KEEP_NAMESPACES` only if its own teardown needs that.

**Not in this phase:** a private repo (deploy key), Argo CD Image Updater, notifications, SSO, changing the admin
password and deleting `argocd-initial-admin-secret` (the Argo CD docs recommend it; a test cluster lives for hours).

### Testing it (locally, without a cluster)

| How                                                                                              | What it proves                                                                     |
| ------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------- |
| `plan -var enable_gitops=true -var enable_karpenter=false`; a `git@` URL and a `/k8s/apps` path  | the three validations stop the plan                                                |
| `helm template argo-cd argo/argo-cd --version 10.20.12 -f values/argo-cd.yaml`                   | 4 Deployments + 1 StatefulSet, no Dex, `server.insecure`, node selector            |
| `helm lint` / `helm template` of `charts/gitops-apps` with `ci/test-values.yaml`; without values | the 8 deny entries, `{{ .path.basename }}` left for Argo CD; `repoURL is required` |
| `terraform validate`, `bash -n`, `shellcheck`                                                    | the Terraform code, the teardown and smoke test changes                            |

---

## Live test 2 (2026-12-17)

Everything on: 3 NAT gateways, Karpenter, observability, GitOps, the cost guardian (installed first), CI connected.
`apply-all.sh` 21m20s (bootstrap 6, infra 55 in 15m36s, platform 49) → `smoke-test.sh` **12/12** (tests 7 and 8 for
the first time) → Grafana and Argo CD → GitOps apps from a test branch → the CI plan against the live environment →
`teardown.sh` 9m42s, nothing left. Running from 10:22 to 12:41 UTC (2 h 19 min); the bill by usage type is the input
of the cost estimate. Times and logs outside the repo (`live-test-2/times.txt`, `apply-all.log`, `teardown.log`).

| Time (UTC) | Karpenter nodes                                 | Why                                      |
| ---------- | ----------------------------------------------- | ---------------------------------------- |
| 10:41      | `t8i.small` + `t8i.medium`, on-demand           | problem 1 (spot) and problem 2 (small)   |
| 10:52      | `c5.large` + `t8i.medium`, spot (2 × gp3 10 Gi) | fixed, `kubectl delete nodeclaims --all` |

Every problem below passed `validate`, `plan`, the linters, `helm template` and the CI: only a run finds them.

### Problem 1: Karpenter launched on-demand only (the spot service-linked role)

- **Symptom:** both app nodes `on-demand`, although the NodePool prefers spot.
- **Checked:** the Karpenter log: `CreateFleet` → `AuthFailure.ServiceLinkedRoleCreationNotPermitted`;
  `aws iam get-role --role-name AWSServiceRoleForEC2Spot` → `NoSuchEntity`.
- **Cause:** spot needs the account-wide `AWSServiceRoleForEC2Spot`; Karpenter's policy may not create it (by design),
  and it falls back to on-demand **without an error anywhere else**.
- **Fix:** created once by hand (`aws iam create-service-linked-role --aws-service-name spot.amazonaws.com`);
  `apply-all.sh` now checks it before the build and offers to create it. Not in Terraform (account-wide, may exist).
- **Lesson:** a fallback hides a failure: check WHAT was launched, not only THAT something was.

### Problem 2: Alloy `Pending` on a small node ("Too many pods")

- **Cause:** a `t8i.small` holds 11 pods (VPC CNI), six of them DaemonSets. Karpenter counts only the DaemonSets that
  exist when it launches a node; Alloy is created last (after Loki), so it did not fit.
- **Fix:** the NodePool excludes `nano`, `micro`, `small`; node-exporter and Alloy get `system-node-critical`.
  Either one alone is not enough: the size makes room, the priority guarantees a node agent its place later too.
- **Lesson:** "which node fits" is decided at launch time with what exists at that moment.

### Problem 3: a local chart's change planned "no changes"

- **Cause:** the helm provider sees a local chart's change only through `Chart.yaml`'s `version`.
- **Fix:** `chartHash` (the SHA-1 of the chart's files) in the values of `karpenter-nodes` and `gitops-apps`;
  the third local chart, `platform-gateway`, got it later (found while writing guide 12: the same gap, not yet hit).
- **Lesson:** a plan shows what the PROVIDER compares, not what changed on disk.

### Problem 4: every GitOps app failed: `resource :Namespace is not permitted in project project`

- **Cause:** `CreateNamespace` is a sync task like any other, and `clusterResourceWhitelist: []` denied the Namespace.
  The design (and these notes) assumed Argo CD creates it outside the project check: wrong.
- **Fix:** the AppProject allows the `Namespace` kind, and a **ValidatingAdmissionPolicy** (`namespace-guard.yaml`)
  closes the gap this opens: for cluster-wide objects Argo CD checks only the kind, so a `monitoring` Namespace
  manifest could take over `monitoring`. The API server now refuses any change of a platform namespace by an Argo CD
  ServiceAccount (built in since Kubernetes 1.30, no extra controller, `failurePolicy: Fail`).
- **Checked live:** `kubectl label ns monitoring ... --dry-run=server --as=<argocd controller SA>` → `Forbidden`; the
  same for `hello` → allowed; the same for me → allowed. The `default` folder → "do not match any of the allowed
  destinations".
- **After the fix:** a failed auto-sync of the same commit is not retried (on purpose, no endless loop): a manual Sync
  (UI or an `operation` patch) or a new commit.
- **Lesson:** an assumption about another program's internals is tested, not written down as a fact.

### Problem 5: deleted applications stayed "Deleting" forever

- **Symptom:** a folder removed from git: the Application got its `deletionTimestamp`, nothing else happened.
  No error, no event, no `DeletionError`.
- **Ruled out one by one:** a leftover `operation` (empty); the controller's queue (restart: no change); "no assigned
  shard" (harmless with one replica); the missing source path (a valid path: no change); the ApplicationSet (two
  Applications made by hand, one with the `/background` finalizer: both stuck). The debug log
  (`controller.log.level: debug`) showed the finalizer step running for 8 ms and doing nothing.
- **Cause:** Argo CD 3 renamed the finalizer: `resources-finalizer.argocd.argoproj.io` (and `/background`,
  `/foreground`). The old `resources-finalizer.argoproj.io` is **ignored silently**. Found by listing the names in the
  controller binary (command in "Useful commands").
- **Fix:** the new name in `applicationset.yaml` (with the check command as a comment); the ApplicationSet updated the
  running app's finalizer by itself. Re-test: a folder removed → the app gone in a moment, the route `404`, the
  namespace kept (empty). `teardown.sh` step 2 got a safety net: an Application still there after 3 minutes gets its
  finalizers removed, with a warning (the namespaces are deleted right after anyway).
- **Lesson:** most guides still show the old name; the source of truth is the running version. And a deletion that
  waits for a controller needs a time limit and a way out.

**Small findings:** a finalizer cannot be ADDED to an object that is being deleted (only removed); the EBS CSI driver
logs `VolumeSnapshot` errors without the `snapshot-controller` addon (noise only); kube-state-metrics may list every
Secret (`yes`, as expected in md 19.1), Alloy only reads pods and logs; the `--list` of `can-i` warns about the
webhook authorizer on EKS (access entries: normal); `fmt -check` also checks the local tfvars (git-ignored).

### The bill: what each part costs

Cost Explorer for 2026-12-17, grouped by `SERVICE` and `USAGE_TYPE` with the quantity (one API call, 0.01 USD): the
unit price of every part is cost / quantity, so a changing environment (node replacements, a spot switch) does not
spoil it. **1.52 USD** in total.

| Usage type                          | Quantity     | USD   | Unit price       | Note                                        |
| ----------------------------------- | ------------ | ----- | ---------------- | ------------------------------------------- |
| `NatGateway-Bytes`                  | 9.1 GB       | 0.437 | 0.048 / GB       | the images of every pod, pulled through NAT |
| `NatGateway-Hours`                  | 9 h          | 0.432 | 0.048 / h        | 3 × 3: a started hour is billed in full     |
| `AmazonEKS-Hours:perCluster`        | 2.03 h       | 0.203 | 0.100 / h        |                                             |
| `BoxUsage:t3.medium`                | 3.97 h       | 0.181 | 0.0456 / h       | the 2 system nodes                          |
| `SpotUsage:c5.large`, `:t8i.medium` | 1.64, 1.68 h | 0.113 | 0.040, 0.028 / h | Karpenter, spot                             |
| `PublicIPv4:InUseAddress`           | 11.8 h       | 0.059 | 0.005 / h        | 3 NAT + 3 NLB addresses                     |
| `LoadBalancerUsage`                 | 2 h          | 0.050 | 0.0252 / h       | idle: no LCUs                               |
| `EBS:VolumeUsage.gp3`               | 0.29 GB-mo   | 0.025 | 0.088 / GB-month | ~90 GB on average                           |
| `BoxUsage:t8i.*` (before the fix)   | 0.27 h       | 0.011 | 0.054, 0.027 / h | problem 1: on-demand                        |

- **The surprise:** the NAT **traffic** cost as much as the NAT **hours**. Every image comes through the NAT, again
  after every node replacement. It is a one-off per build (4-9 GB), shown separately by `cost-estimate.sh`.
- **The check:** the model (0.472 USD/h × 2.32 h + 0.44 USD of NAT traffic = 1.54) matches the bill (1.52).
- **Not on the bill:** the control plane logs (inside the CloudWatch free tier) and the cost guardian (Lambda free
  tier; Cost Explorer is called only by the weekly AI summary).
- **Karpenter nodes per stack**, from the requests: observability alone (~0.4 vCPU, ~2 GiB, ~13 pods with the
  DaemonSets) fits one medium node; with GitOps (+5 pods) the 17-pod limit needs a second one. Observability without
  GitOps is the next live run's check.
- **Prices in the script, not from the Pricing API:** the API has no spot prices, is slower and needs a right more.
  Measured from the bill, with a date and the region, and a warning for another region.

### Testing GitOps from a branch

Argo CD follows `gitops.revision` (normally `main`). For the test: push a branch, `revision = "<branch>"`, platform
plan + apply (1 change), test, back to `main`, apply. The branch must be built from the branch with the fixes, or the
platform apply would undo them. The steps are in `k8s/apps/README.md` ("Testing a change from a branch").

### Working in the terminal: lessons (2)

| What happened                                                       | Lesson                                                                                           |
| ------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------ |
| the Grafana password did not work                                   | `output -raw` prints no newline: the prompt sticks to it. `\| clip.exe` (WSL) copies it exactly  |
| the Grafana Dashboards menu looked empty                            | the submenus (Starred, Playlists) are not the list: click "Dashboards" or open `/dashboards`     |
| `kubectl get applications -w` printed nothing for minutes           | `-w` prints only objects: no header until the first one; the generator reads git every 3 minutes |
| the plan of an edited ApplicationSet did not change the running app | an apply was skipped: check the LIVE object (`-o jsonpath`), not only the file                   |
| `git push` was refused after a rebase                               | the branch history changed: `git push --force-with-lease` (only if nobody else pushed)           |
| `kubectl label ... --dry-run=server --as=<sa>`                      | the full admission chain (RBAC, policies) without a change: the safe way to test a policy        |

## Open items for the next live test

Closed by the first project's live test (2026-12-20, [helpdesk-cloud-native](https://github.com/SziNo/helpdesk-cloud-native)):
the image push through `ecr-push.yml` with the immutable subject (three pushes, all green), the AI cost summary
(Claude Haiku 4.5 through the `eu.` inference profile, mail sent), and observability without GitOps (one Karpenter
node for the stack, as `cost-estimate.sh` assumes).

Still open:

- **The `snapshot-controller` addon:** decide (VolumeSnapshots for backups, two small pods on the system nodes) or
  leave the EBS CSI log noise.
- **The teardown safety net** for stuck Applications: still to be seen acting in a log (it should print nothing on a
  clean run).
- **The second project's platform changes** (above, "Not tested live yet").
- **An S3 gateway endpoint** (free): the ECR image layers (EKS add-ons) come from S3, so they would not go through the
  NAT. Measure the NAT bytes of a build with and without it.

## The first project: helpdesk-cloud-native

Built on this template from 2026-12-07 to 2026-12-20 and tested live end to end: the frontend on S3 + CloudFront,
the API through a CloudFront **VPC origin** to the platform's Gateway set to `internal`, RDS PostgreSQL, the External
Secrets Operator, a push deploy through CodeBuild inside the VPC (the EKS API is closed to GitHub's runners), and a
Grafana dashboard from the app's JSON logs. Its own notes: `docs/project-notes.md` in that repository.

**What it gave back to the platform** (this pull request):

| Found in the project's live test                                                                                        | The platform's change                                                                                                                                                                 |
| ----------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `source scripts/lib/common.sh` in a terminal turned strict mode on there; the next failing command closed the terminal  | `common.sh` refuses an interactive shell (`$-` has `i`), with `return 1`: `exit` would close the very terminal                                                                        |
| `CloudFront distributions still there: None` after a clean teardown                                                     | `None` is the AWS CLI's text for "nothing found": `teardown.sh`'s report treats it as empty                                                                                           |
| `cost-estimate.sh` counted public IPv4 addresses for an internal NLB (0.010 USD/h too much)                             | it reads `gateway.scheme`: an internal NLB has none                                                                                                                                   |
| both replicas of the backend on one spot node: an interruption left no pod for a few seconds, the PDB notwithstanding   | README tip: spread by node as a rule (`kubernetes.io/hostname`, `DoNotSchedule`)                                                                                                      |
| the first deploy into an empty namespace failed: the migration Job used the app's ServiceAccount, applied only after it | README tip: a deploy must work into an empty namespace; a Job before the app gets its own ServiceAccount                                                                              |
| the project carried a byte-for-byte copy of this `docs/` folder                                                         | README, "Building a project": a project keeps `project-notes.md` and `project-questions.md`, and links the platform's docs instead of copying them; a template merge brings them back |
| a learning account must cost nothing when idle                                                                          | README step 9: the cost guardian on before the build, off after the teardown                                                                                                          |

**The bill** (Cost Explorer the next day, eu-west-1 and global, the day before as the baseline: 0): **1.33 USD** for a
cluster that lived 2.2 hours. Without the one-off images it is 0.40 USD an hour, against the estimate's 0.41; the
images through the NAT were 9.2 GB (0.44 USD, the top of the estimate's 4-9 GB: the load test's extra nodes pulled them
too). Not in the estimate, as it says: 0.09 USD of traffic between the zones, mostly the load test. RDS 3 cents, Amazon
Nova 0.00005 USD, CloudFront and Cognito 0 (free tiers).

**The platform itself held:** every root applied without an error, the internal Gateway worked as designed (its
NLB's DNS name has no `internal-` prefix: the scheme is read from the Service's annotation, never guessed from the
name), Karpenter handled a real spot interruption by itself (the interruption queue, two new nodes), and the teardown
left nothing (21 minutes, every service asked directly afterwards).

## Scaling: a guide and an example, not a module

The first project raised the question: is an HPA part of a good platform, and what if Karpenter is off?

| Decision                      | Chosen                                                                                                          | Rejected, and why                                                                                                                      |
| ----------------------------- | --------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| Where the HPA lives           | in each app's manifests, from a copyable example (`k8s/examples/scaling/`)                                      | in the platform: only the app knows its numbers (min, max, the target), and an HPA of no app scales nothing                            |
| The example's form            | a full, commented Kustomize folder (Deployment, HPA, PDB) that nothing applies                                  | an empty `hpa.yaml` placeholder: teaches nothing, and an empty file in a Kustomize list breaks the render                              |
| Keeping it correct            | rendered and checked by kubeconform in the `helm-charts` job                                                    | a new CI job: a new required check, and every repository made from the template would need its ruleset changed                         |
| The alternatives to Karpenter | compared in guide 13 (fixed node group, Cluster Autoscaler, Auto Mode, Fargate), with what each would need here | built as switches (`enable_cluster_autoscaler`): code that never runs is never tested; an untested switch is worse than a page of text |

## The second project: feedback-insights-cloud-native

Built on this template from 2026-12-21 to 2026-12-23 and tested live end to end: a company's customer feedback
tagged by a Bedrock model (Amazon Nova Lite through an `eu.` inference profile) from a worker pod with Pod Identity,
SQS with a dead-letter queue, RDS MySQL, the External Secrets operator, and **GitOps on**: the CI only writes a
commit (a GitHub App bot opens the tag bump pull request), Argo CD deploys. An HPA under a load test (2 → 6 pods, no
errors) and a node killed under traffic (Karpenter replaced it in about 30 seconds). The bill: 1.59 USD. Its own
notes: `docs/project-notes.md` in that repository.

**What it gave back to the platform** (this pull request):

| Found in the project                                                                                                   | The platform's change                                                                                                      |
| ---------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------- |
| the first sync failed while RDS was still being built, and stayed failed: Argo CD's default retry had run out          | the ApplicationSet's `retry`: 10 tries, 10 s doubling up to 3 minutes (about 20 minutes)                                   |
| a file missing from git, yet `kubectl kustomize \| kubeconform` was green (GitHub's default shell has no pipefail)     | `defaults.run.shell: bash` on the `helm-charts` job                                                                        |
| the project's `k8s/apps` and `k8s/jobs` needed their own CI step, with CRD schemas                                     | the `helm-charts` job checks them too (nothing to check in the template itself), with a pinned CRD catalog                 |
| images on GHCR: no ECR needed, but `ecr_repositories = []` broke the `ecr-push` policy (an empty resource list)        | the policy has `count = 0` with no repositories; the role stays, with no rights; a `moved` block for existing environments |
| the dashboard ships with the app, in git; Argo CD may not write into `monitoring`                                      | Grafana's sidecar loads dashboard ConfigMaps from every namespace                                                          |
| the project namespaces got the `restricted` pod security level from the project (a project could lower it)             | the ApplicationSet's `managedNamespaceMetadata` sets `restricted` (enforce and warn) on every project namespace            |
| the operator's namespace `external-secrets` was not denied: an app folder of that name would deploy into it            | `gitops.extra_denied_namespaces` (optional, default `[]`): the project's own namespaces join the deny list                 |
| the scaling example said "never two pods on one node", but `maxSkew: 1` gave 3 + 3 on 2 nodes in the load test         | the comment says what `maxSkew: 1` means: even, not one per node                                                           |
| while fixing that comment: with a single apps node the spread lets both pods stack on it (only existing nodes count)   | `minDomains: 2` in the example: the second pod waits, Karpenter starts a second node                                       |
| the worker's Bedrock rights: the model only through the profile (`bedrock:InferenceProfileArn` condition), tested live | the AI cost summary's role got the same shape (`dynamic` statements: a profile ID or a plain model ID)                     |

### Decisions

| Decision                      | Chosen                                                       | Rejected, and why                                                                                                                                                                        |
| ----------------------------- | ------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| How long a sync is retried    | about 20 minutes (RDS took about 10 in the live test)        | Argo CD's default (a few minutes): too short for a fresh lab; an unlimited retry: a really broken app would retry for ever, quietly                                                      |
| Where `restricted` is set     | the ApplicationSet (the platform)                            | a `Namespace` manifest in git: the AppProject forbids it, and the project could lower its own level                                                                                      |
| The extra denied namespaces   | an `optional(list(string), [])` field of the `gitops` object | `external-secrets` fixed in the platform's list: the platform does not install it, and the next project may use another operator; a required field: every tfvars made before would break |
| No ECR repositories           | no policy, the role stays                                    | no role either: the scripts, the CI secrets and the outputs expect the ARN, a lot of changes for no gain; keeping the policy: IAM refuses it                                             |
| Bedrock rights in the summary | the profile, and the model only with the profile condition   | as before (the model in every region without a condition): it worked, but a direct call of the model was allowed too, a right the code never uses                                        |

### Two open questions of the project, answered

- **The GitHub OIDC provider stayed in the account after the teardown.** On purpose: with
  `create_github_oidc_provider = false` Terraform only reads it (a `data` source), so a destroy never deletes it.
  There is one per account, other projects' CI may trust it, and it is free. With `true` the teardown deletes it with
  the rest. The tfvars example says so now.
- **Did the AI cost summary ever work?** Yes: in the first project's live test (2026-12-20) it summarized 5 services
  with Claude Haiku 4.5 through the `eu.` profile. Why the doubt: the mail is sent even when the model fails (its first
  line is then `(The AI summary failed: ...)`), so "a mail arrived" alone proves nothing; and an Anthropic model may ask
  for Bedrock's one-time use case form. The tfvars example names both, and Amazon Nova as a model with no form.

**Tested live in the third project** (2026-12-27): the summary's Bedrock policy (Amazon Nova Lite, mail sent),
`ecr_repositories = []` with a real apply, `extra_denied_namespaces` in the AppProject (`external-secrets` denied),
and Karpenter starting a second node for `minDomains: 2`. All four held.

## The third project: timeledger-cloud-native

Built on this template from 2026-12-24 to 2026-12-27 and tested live end to end: a multi-tenant timesheet (Angular,
Spring Boot, PostgreSQL 18 on RDS) with sign-in by Cognito (the tenant in the access token, rotating refresh tokens),
tenants kept apart by row-level security, GitOps with no ECR at all, and the furthest platform test so far: a k6 load
took the API from 2 to 6 pods and Karpenter from 2 to 4 apps nodes and back (consolidation, the PDB held), an alert
caused on purpose, a deploy and a rollback by `git revert` (3 min 22 s), then a teardown checked by every service. Its
own notes: `docs/project-notes.md` in that repository (phase H has the 23 points with their results).

**What it gave back to the platform** (this pull request):

| Found in the project                                                                                                          | The platform's change                                                                                                                                        |
| ----------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| the first sync passed only at retry 9 of 10: a secret got its value late, and External Secrets backed off (128 s, 256 s, ...) | the ApplicationSet retries without a count limit (`limit: -1`; still at most 3 minutes between tries)                                                        |
| with an unlimited retry, a broken app would retry quietly for ever                                                            | with observability: Argo CD's metrics, a ServiceMonitor and two alerts, `ArgoCdAppNotSynced` and `ArgoCdAppUnhealthy` after 30 minutes                       |
| the same late secret: a force-sync by hand fixed it at once                                                                   | `apply-all.sh` force-syncs every ExternalSecret right after the app root                                                                                     |
| both GitOps projects wrote the same app-root support into their scripts (apply, destroy before the Gateway, validate)         | `apply-all.sh`, `teardown.sh` (step 2b) and `terraform-pr.yml` know an optional `terraform/app`; the template still builds without one                       |
| a medium node takes 17 pods; a platform node already had 14 (DaemonSets, Argo CD, Prometheus, Loki, External Secrets)         | `karpenter_node_pool.excluded_instance_sizes` (optional, default as before): a project with many pods adds `medium`                                          |
| the AI summary advised spot instances (the Karpenter nodes are spot already), and its Bedrock line was not this project's     | the prompt lists what the platform already does and asks for advice only from the table; with `COST_SCOPE=region` the mail says the numbers are the region's |
| the tagging API listed 40 deleted resources after the teardown                                                                | `scripts/leftovers.sh`: every kind of resource asked directly, read-only, filtered on the project's names and tags                                           |
| Grafana's password: the lookup of the chart's Secret by label found nothing                                                   | `scripts/ui.sh grafana / argocd`: the password from its real source, then the port-forward                                                                   |
| the load test took longest because of the token (5 minutes, and rotation: the browser used the refresh token first)           | `k8s/examples/loadtest`: a k6 Job, the token exchanged in `setup()`, the targets in a ConfigMap                                                              |
| the deploy bot's pull request needs auto-merge, set by hand in each project                                                   | `github-setup.sh` sets squash merges, auto-merge and branch deletion                                                                                         |
| a project's CI failed twice on schema downloads (raw.githubusercontent.com)                                                   | `.github/scripts/kubeconform-dir.sh`: the schemas cached between runs (`actions/cache`), a download failure tried again                                      |

### Decisions

| Decision                          | Chosen                                                                              | Rejected, and why                                                                                                                                                       |
| --------------------------------- | ----------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| The sync retry                    | no count limit, plus an alert after 30 minutes                                      | 10 tries (the second project's choice): it nearly ran out; more tries: still a number someone will hit. The earlier worry, "quietly for ever", is the alert's job now   |
| Where the Argo CD alerts live     | in Argo CD's own chart values (`controller.metrics.rules`), only with observability | a PrometheusRule in the gitops-apps chart: its CRD would not exist without observability, and the chart would fail                                                      |
| More pods per node                | an optional list of excluded sizes, default unchanged                               | VPC CNI prefix delegation: more IPs per node, but every node's `maxPods` must be set to match, on the system node group and Karpenter's: a change for a live test first |
| The app root in the scripts       | generic: apply after the platform, destroy before the Gateway, force-sync           | each project's own copy (two copies already); project-specific checks (an internal Gateway, GitOps on) stay in the project's `apply-all.sh`                             |
| The leftover check                | a separate, read-only script                                                        | inside `teardown.sh`: a teardown that ends with 30 AWS calls is slower, and the check is useful on its own (before a build, the next morning)                           |
| The ECR role with no repositories | stays (the second project's decision)                                               | deleting it: the scripts, the CI secrets and the outputs expect the ARN; it has no rights without repositories                                                          |

**The platform itself held:** every root applied, the ApplicationSet deployed the app with the Sync hooks in order,
the internal Gateway and CloudFront's VPC origin worked, Karpenter added nodes under load in about a minute and removed
the new ones about 10 minutes after the HPA scaled down (one at a time, the PDB kept a pod), Argo CD picked up a merge
in 3 minutes, and the teardown left nothing (21 minutes, every service asked afterwards).

**Not tested live yet** (the AIOps platform's first build checks them): the Argo CD alerts (their values are in the
chart's documented format, but only a live Prometheus shows them), the app-root steps in the template's own scripts
(copied from the project, where they ran), the excluded sizes setting, the cost summary's new prompt, `ui.sh`,
`leftovers.sh` (its checks ran in the project's live test as a one-off script), and the load test example.

## Next: the AIOps platform

The fourth repository comes from this template (upstream), and runs a test application with faults injected on
purpose (Dishpatch: .NET, Vue, PostgreSQL, Valkey, SQS) to test an AIOps pipeline: alerts grouped and deduplicated,
correlated with the topology and recent changes, ranked and summarized with the evidence cited. Its first build is
also the live test of this pull request.

**Update (2026-12-28):** the plan changed. [aiops-platform-template](https://github.com/SziNo/aiops-platform-template)
is a template built on this one, not a project: an AIOps layer for any application, with its own generic formats and
scorer. A project with a real application comes later, made from it. The README lists it in its own section,
"Templates built on this template", apart from the projects.

**The hook it needed here:** `extra_values` on the observability module, more kube-prometheus-stack values from the
root, applied after the module's own. The AIOps layer turns on Prometheus' remote-write receiver with it (Tempo writes
the metrics it makes from traces), and later an Alertmanager route. Without the hook it would have to edit the module
itself, and every later change of the module here would conflict when it merges this template.
---

## Useful commands

Collected from every phase, without repeats. `<…>` = fill in (never type the `<`: it is input redirection).

### Terraform

```bash
terraform -chdir=terraform/<root> init -reconfigure            # after a teardown (backend changed s3 → local)
terraform plan -out=tfplan && terraform apply tfplan           # apply exactly what was shown
terraform plan -no-color | grep -E '^\s+# |Plan:'               # addresses + summary (-no-color: ^ matches)
terraform plan -no-color 2>&1 | tail -30                       # when a filtered output is suspiciously empty
terraform output -raw <name>                                   # no quotes: usable inside another command
terraform fmt -recursive && terraform validate
terraform console                                              # try cidrsubnet(...), local.x, keys(local.x)
terraform state list / state show '<address>'

# a module alone (delete its lock file afterwards: a module needs none)
(cd terraform/modules/<module> && terraform init -backend=false && terraform validate && rm -rf .terraform .terraform.lock.hcl)
```

### AWS CLI

```bash
aws sts get-caller-identity                                   # who am I (AIDA… user, AROA… / assumed-role/ role)
aws configure list                                            # profile, key source, region
aws eks describe-cluster-versions --query 'clusterVersions[?versionStatus==`STANDARD_SUPPORT`].clusterVersion' --output text
aws eks describe-addon-versions --addon-name <addon> --kubernetes-version <v> --query 'addons[0].addonVersions[0].addonVersion' --output text
aws eks describe-addon-configuration --addon-name <addon> --addon-version "$VER" --query podIdentityConfiguration
aws eks list-access-entries --cluster-name <cluster>
aws eks list-associated-access-policies --cluster-name <cluster> --principal-arn <arn>
aws eks list-pod-identity-associations --cluster-name <cluster> --namespace kube-system
aws iam list-open-id-connect-providers                        # one GitHub provider per account
aws iam get-role --role-name <project>-gha-plan --query 'Role.AssumeRolePolicyDocument.Statement[].Condition'
aws iam simulate-principal-policy --policy-source-arn <arn> --action-names <a> <b> \
  --query 'EvaluationResults[].{Action:EvalActionName,Decision:EvalDecision}' --output table
curl -s https://checkip.amazonaws.com                         # my IP for public_access_cidrs (/32)

# what blocks a VPC delete
aws ec2 describe-security-groups --region <region> --filters Name=vpc-id,Values=<vpc> \
  --query 'SecurityGroups[?GroupName!=`default`].[GroupId,GroupName]' --output table
aws ec2 describe-network-interfaces --region <region> --filters Name=vpc-id,Values=<vpc> \
  --query 'NetworkInterfaces[].[NetworkInterfaceId,Status,InterfaceType,Description]' --output table

# everything with our Owner tag, counted by type (the tagging API also lists recently deleted resources)
aws resourcegroupstaggingapi get-resources --region <region> --tag-filters Key=Owner,Values=<owner> \
  --query 'ResourceTagMappingList[].ResourceARN' --output text | tr '\t' '\n' \
  | awk -F: '{split($6,a,"/"); print $3":"a[1]}' | sort | uniq -c

# the tags a volume was CREATED with (the volume can be gone; CloudTrail lags 5-15 minutes)
aws cloudtrail lookup-events --region <region> --lookup-attributes AttributeKey=EventName,AttributeValue=CreateVolume \
  --start-time "$(date -u -d '-30 min' +%FT%TZ)" --query 'Events[].CloudTrailEvent' --output text \
  | jq -r '"\(.responseElements.volumeId // "-"): " + ([.requestParameters.tagSpecificationSet.items[]?.tags[]? | "\(.key)=\(.value)"] | join(", "))'

# cost guardian
aws ce list-cost-allocation-tags --tag-keys Project            # AccessDenied in a member account → cost_scope "region"
aws bedrock-runtime converse --model-id <id> --messages '[{"role":"user","content":[{"text":"OK?"}]}]'
aws sns list-subscriptions-by-topic --topic-arn "$(terraform -chdir=terraform/account output -raw sns_topic_arn)"
aws logs tail /aws/lambda/<project>-cost-guardian-leftovers --since 1h
aws scheduler list-schedules --query 'Schedules[].{name:Name,state:State}'
```

### kubectl

```bash
kubectl auth whoami && kubectl auth can-i --list
kubectl auth can-i list secrets -n <ns> --as=system:serviceaccount:<ns>:<sa>
kubectl get nodes -L node-role,karpenter.sh/capacity-type,node.kubernetes.io/instance-type
kubectl get storageclass                                       # which one is (default)
kubectl get nodepools,nodeclaims
kubectl get apiservice v1beta1.metrics.k8s.io && kubectl top nodes
kubectl get deploy,svc -A -l gateway.envoyproxy.io/owning-gateway-name=public   # where the Envoy proxy runs
kubectl describe httproute <name> -n <ns>                      # Accepted? (the namespace label)
kubectl exec -n <ns> <pod> -- env | grep AWS_CONTAINER_CREDENTIALS_FULL_URI     # Pod Identity in the pod?
kubectl get --raw /api/v1/namespaces/<ns>/services/<svc>:<port>/proxy/<path>    # a Service through the API server

# observability
kubectl -n monitoring get pods -o wide
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80       # admin + the output password
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090  # Status → Targets
kubectl -n monitoring logs ds/alloy

# GitOps
kubectl -n argocd get applicationset project-apps -o jsonpath='{.status.conditions}' | jq
kubectl -n argocd get applications                             # SYNC STATUS, HEALTH STATUS
kubectl -n argocd describe application <app>                   # why OutOfSync / Degraded
kubectl -n argocd port-forward svc/argo-cd-argocd-server 8080:80
kubectl -n argocd get application <app> -o jsonpath='{.metadata.deletionTimestamp} {.metadata.finalizers}'  # stuck?
kubectl -n argocd patch configmap argocd-cmd-params-cm --type merge -p '{"data":{"controller.log.level":"debug"}}'
kubectl -n argocd rollout restart statefulset/argo-cd-argocd-application-controller   # the log level after a restart
# the finalizer names THIS Argo CD version knows (after an upgrade)
kubectl -n argocd exec argo-cd-argocd-application-controller-0 -- sh -c \
  "grep -aoE 'resources-finalizer[a-z0-9./-]*' \$(command -v argocd-application-controller) | sort -u"
kubectl label ns monitoring x=1 --dry-run=server --as=system:serviceaccount:argocd:argocd-application-controller  # the guard
terraform -chdir=terraform/platform output -raw grafana_admin_password | clip.exe   # WSL: no newline, straight to the clipboard
```

### Helm

```bash
helm search repo <repo>/<chart> --versions | head -3
helm show values / chart / crds <chart> --version <v>          # what a version offers, no cluster needed
helm lint <chart> -f <chart>/ci/test-values.yaml
helm template <real release name> <chart> -f <values> -n <ns> > /tmp/out.yaml   # the REAL release name
grep -rn '{ {' terraform --include='*.yaml'                  # did a formatter break a template?
```

### GitHub (gh)

```bash
gh pr create --base main --title "…" --body "…"
sleep 15 && gh pr checks --watch
gh pr merge <number> --squash --delete-branch
gh run list --limit 10 ; gh run watch <run-id> ; gh run view <run-id> --log-failed | tail -60
gh workflow run ecr-push.yml -f app=<app>
gh api "repos/<owner>/<repo>/actions/runs/<run-id>/pending_deployments"   # what waits for approval
gh variable list ; gh secret list ; gh secret list --env production
gh api repos/<owner>/<repo>/actions/oidc/customization/sub              # the OIDC subject format
gh api "repos/<owner>/<repo>/rulesets" --jq '.[] | {id, name, enforcement}'
a=actions/checkout; gh api "repos/$a/commits/$(gh release view -R "$a" --json tagName --jq .tagName)" --jq .sha   # SHA for pinning
```

### Git, linters, shell

```bash
git check-ignore -v -n <path>                    # which rule ignores a path ("::" = not ignored)
git diff --stat ; git diff -w --stat             # -w: without whitespace (a formatter's changes)
git diff --cached -M --stat                      # renames after a move
git ls-files --deleted -z | xargs -0 git restore --
bash -n scripts/*.sh && (cd scripts && shellcheck -x ./*.sh lib/*.sh)
actionlint ; GH_TOKEN=$(gh auth token) pipx run zizmor .github/workflows
script -a ~/live-run-$(date +%F).log             # log a session: type it ALONE, then the next command
python3 -m venv ~/.venvs/aws && ~/.venvs/aws/bin/pip install boto3
```

## Four fixes from the AIOps template's live test (2026-12-29)

The [AIOps template](https://github.com/SziNo/aiops-platform-template), built on this one, had its first live test.
Most of what it found was its own; four things were this template's, so they are fixed here first and reach it with
the next upstream merge.

| What happened there                                                                                                  | The fix here                                                                                                                               |
| -------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| A Deployment created one second after its Pod Identity association got no AWS credentials (until a restart)          | `pod-identity-role` waits 20 seconds after a new association (`terraform_data` + `sleep`); every caller already waits for the whole module |
| A values file the external chart's templates could not take (Tempo, `jaeger: null`) failed in the middle of an apply | `external-charts` CI job: each external chart rendered at its pinned version with our values file (the file's first line names the chart)  |
| The teardown's wait for the load balancers printed `LoadBalancerNotFound` (one was deleted between two calls)        | `teardown.sh` reads the tags one load balancer at a time: a deleted one is simply gone                                                     |
| `leftovers.sh` listed the upstream template's GitHub variables, not the project's (a checkout with two remotes)      | every `gh` call names the repository (`gh_repo` in `scripts/lib/common.sh`)                                                                |

**Why only now:** the template's own projects had one remote each, and their Deployments came seconds later than
the association (a Helm release's own steps), so neither race showed. The external charts were always rendered by
Terraform alone. The AIOps template changed both: an upstream remote, and a Terraform-made Deployment right after its
role.

**Not required yet:** `external-charts` reads the charts' repositories over the network; it becomes a required check
once it has proved quiet.

## A fix from Dishpatch's live session (2026-12-30)

[dishpatch-cloud-native](https://github.com/SziNo/dishpatch-cloud-native) (on the AIOps template, which is on this
one) has two remotes: `origin`, the project, and `upstream`, the AIOps template. Setting up its deploy bot by hand,
`gh variable set` without `--repo` wrote the variable into the **upstream template**; the next morning `gh variable
list` still answered "multiple remotes detected", although `gh repo set-default` had been run the evening before.

The scripts were half-protected: every call passed `--repo "$(gh_repo)"`, but `gh_repo` itself asked `gh repo view`,
the same guess (gh prefers a remote named `upstream`, or refuses), and three scripts called `gh repo view` directly.
`gh repo set-default` fixes one folder on one machine: someone who forks the project has the same two remotes and
none of that setting.

| Before                                                                                    | Now                                                                                                                                                                                       |
| ----------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `gh_repo` = `gh repo view` (gh's guess between the remotes)                               | `gh_repo` reads `origin`'s URL (https, ssh, `git@`, with or without `.git`); `GH_REPO`, if set, wins                                                                                      |
| `apply-all.sh`, `github-setup.sh`, `github-ci-secrets.sh` asked `gh repo view` themselves | they use `gh_repo`                                                                                                                                                                        |
| a `gh` call without `--repo` in a script went where gh guessed                            | `common.sh` exports `GH_REPO` from `origin`, so every `gh` call in a script goes to the project (if origin is not GitHub, nothing is exported, and only a script that needs GitHub stops) |
| the README's hand commands did not mention it                                             | the README says when to add `--repo` or `export GH_REPO`                                                                                                                                  |

**Why `origin`:** the README clones your copy as `origin`; a template you take changes from is always a second remote
(`upstream` in the projects, `template` in this README). Tested with a checkout that has both, and with every URL form.

## A race from Dishpatch's live session (2026-12-30)

The platform apply failed on Karpenter's Helm release: `failed calling webhook "mservice.elbv2.k8s.aws" ... no
endpoints available for service "aws-load-balancer-webhook-service"`. The AWS Load Balancer Controller registers a
mutating webhook for every new Service as soon as its chart is installed, before its pods are ready; until then, any
Service is refused. Karpenter's chart creates a Service, and nothing ordered it after the controller: the two releases
ran side by side. In every earlier build the controller won by a few seconds; this time Karpenter started 5 seconds
before the controller finished.

| Before                                                            | Now                                                                                   |
| ----------------------------------------------------------------- | ------------------------------------------------------------------------------------- |
| Karpenter installed in parallel with the LB Controller            | `module.karpenter` has `depends_on = [module.lb_controller]`                          |
| observability and GitOps after Karpenter only (with it off: none) | both name `module.lb_controller` too, so they wait for the webhook with Karpenter off |

The Envoy Gateway release already had this `depends_on` (for the NLB, `gateway.tf`). The cost: Karpenter starts about
half a minute later in a fresh build.

## The smoke test and an internal Gateway (Dishpatch's live session, 2026-12-30)

`smoke-test.sh` hung in test 1 for many minutes. With `gateway.scheme = "internal"` the NLB has private addresses
only, but the test called it with `curl` from the laptop, with no timeout: every one of the 30 tries waited for the
connection until the operating system gave up. `apply-all.sh` already said "the smoke test calls it from a pod", but
the test never did; the helpdesk project, the first with an internal Gateway, ran its own checks instead.

| Before                                                   | Now                                                                                                                                                    |
| -------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------ |
| test 1 always called the NLB with `curl` from the laptop | `http_code`: an internal NLB is called from a short-lived busybox pod in the test namespace (`wget`), an internet-facing one from the laptop as before |
| no timeout: a silent address held each try for minutes   | 10 seconds a try (`wget -T 10`, `curl --max-time 10`)                                                                                                  |
| the log line did not say which way the test went         | it names the scheme and, for an internal NLB, "called from a pod"                                                                                      |

## A second try after an outside server failed (Dishpatch's live session, 2026-12-30)

The platform apply stopped once because GitHub's download servers answered 503 for a few minutes (the Beyla chart:
`Error locating chart ... failed to fetch ... 503 Service Unavailable`). Nothing was wrong with the code, and running
`apply-all.sh` again was the fix; but the script had only said "terraform apply failed".

`tf_apply` (`scripts/lib/common.sh`) now keeps the apply's output, and when it shows that a server outside this code
did not answer (5xx from a download, a timeout, a lookup or TLS failure, AWS throttling: `TRANSIENT_ERRORS`), it says so,
reminds to look for a half-made Helm release, and asks whether to try again. Yes waits a minute and starts over with a
new plan, shown and asked like the first: the old plan is stale after a partial apply, and what was made is not made
twice. Any other failure stops as before. Helm's own "context deadline exceeded" is not in the list: it means the pods
did not get ready, a real problem.

Tested with a stand-in `terraform`: a 503 on the first apply, then success (two applies, one wait); a webhook error
(no second try).

## leftovers.sh: the app roots' cache and CloudFront's small pieces (Dishpatch, 2026-12-30)

Dishpatch's checklist said to look at SQS, ElastiCache and Cognito in the console, because `leftovers.sh` did not.
Read again: SQS (any queue with the project's prefix) and Cognito were already there; ElastiCache was missing, and so
were three free CloudFront objects an app root makes next to its distribution. They cost nothing, but one left behind
blocks the next build, which wants the same name.

| New section or line                                   | What it lists                                                    |
| ----------------------------------------------------- | ---------------------------------------------------------------- |
| ElastiCache                                           | replication groups, serverless caches, snapshots with the prefix |
| CloudFront functions, response headers policies, OACs | the ones whose name starts with the project's                    |

## The README round after the Dishpatch live session (2026-12-30)

The README's "When something goes wrong" got the three things the session ran into that are not bugs in this code: an
outside server's outage during an apply (the script now offers a retry), a half-made Helm release, and Argo CD's
3-minute look at git. "Day to day" says that `gh pr checks` and `gh pr merge` need the number when `--repo` is given.
"The twelve factors" shows where each factor has its place on this platform; no code changed for it.

## Where to find what, `ui.sh urls`, the deploy bot guide (2026-12-31)

Three questions came up in every live session: what runs in this build, how do I open it, where is the website. The
README got "Where to find what" (each UI, how it is opened, and why nothing is published but the Gateway), and
`ui.sh urls` prints the same for the build at hand, without a password: Grafana, Prometheus, Alertmanager, Argo CD,
the Gateway's address and whether it is reachable from here, and a project's `terraform/app` outputs ending in
`_url`.

The deploy bot, a GitHub App that writes a new image tag into git for a GitOps project, was explained only in the
projects that use it (Timeledger, Dishpatch). It is a platform pattern, so it has a guide here now
(`docs/guides/ci-cd/05-the-deploy-bot.md`), with the projects' cases as examples; a project's README links to it.
"When something goes wrong" got two rows from Dishpatch's last day: a pull request that must be brought up to date
before it merges, and Dependabot that leaves a pinned package alone.

## A subnet that would not go: the VPC CNI's left-behind interface (2026-12-31)

Dishpatch's third teardown waited on one private subnet for 14 minutes and more. What held it: one network interface
described `aws-K8S-i-...`, made by the VPC CNI (`aws-node`) for a node, `available` (attached to nothing), its node
terminated. The node went before `aws-node` could give the interface back, and with the cluster gone nothing would.
Deleted by hand, the destroy went on. The teardown now runs a watcher during the infra destroy that deletes exactly
such interfaces (unattached, `aws-K8S-*`, in this project's VPC: nobody else's), and the leftover check lists them.

Then the VPC waited too: EKS's own cluster security group (`eks-cluster-sg-dishpatch-eks-...`) was still there. EKS
deletes it with the cluster, but that interface still used it at that moment. Deleted by hand, the VPC went in
seconds. The same watcher now deletes that group as well, only after the cluster is gone (its describe fails), and
the leftover check lists it.

## The learning material for someone new (2026-12-31)

With the projects done, the repository is mostly for learning from. Read as someone who has never seen AWS,
Kubernetes or Terraform, the guides started too late: Stage 0 of the learning path was already about permissions, and
"pod", "subnet" or "state" were never explained, only used. And the four projects, the best examples of every topic,
were linked only from the README's table.

| Added                                     | Why                                                                                                                                |
| ----------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------- |
| `docs/guides/00-foundations.md`           | every basic idea in plain words, each with an example from the platform and the projects                                           |
| `docs/guides/glossary.md`                 | one line per word, with the guide that explains it                                                                                 |
| `docs/guides/the-projects-as-examples.md` | the four projects topic by topic (way in, identity, deploy, waves, data, scaling...), and their live-test failures as case studies |
| check questions, topic 17 "The basics"    | to test the foundations before the guides                                                                                          |
| learning path: "Before you start"         | the order for someone new: foundations, topic 17, the glossary open, the projects page                                             |
| "In the projects" in each guide's "More"  | from a topic straight to where a real application used it                                                                          |

The projects page only describes what is in the projects' own repositories and notes; nothing of an incident's known
cause (the AIOps recordings' truth) is in it.

## The three earlier projects took the later fixes (2027-01-02)

Helpdesk, Feedback and Timeledger had stayed on the template as it was when they were made (`c78e75a`, `b28010c`,
`a2b0468`). They were brought up to `844c1a9`, checked offline and by their CI, **not** tested live.

| Found                                                                                                                                             | What came of it                                                                                                                                              |
| ------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| the docs said "`git merge upstream/main`" for every project, but these three were made with "Use this template" and share no history: git refuses | the projects page explains both ways and the patch for these three; 17.12 asks it                                                                            |
| their rulesets allow only squash merges, which would throw away a linked history anyway                                                           | no link was made: the template's commit is written down in each project's notes                                                                              |
| `teardown.sh` merged without a conflict in Helpdesk and would have destroyed the app root twice (its step 1b, the template's 2b)                  | made by hand there. 1b is right when the app's namespace is Terraform's, 2b when it is Argo CD's                                                             |
| the same scripts conflict in every project: `apply-all.sh`, `teardown.sh`, `cost-estimate.sh`                                                     | accepted for now: each project's own checks, order and prices are there. Hooks the scripts would call (a project's own file) would end it: an idea for later |
