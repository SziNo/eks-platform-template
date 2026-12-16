# 00. The big picture: four roots, one platform

## The problem

An EKS platform is many pieces: a bucket for the state, a network, a cluster, nodes, identities, controllers that
run inside the cluster, optional stacks, and a cost safety net. They do not all live at the same time, they do not all
change at the same speed, and some of them cannot even be _configured_ before others exist. This guide shows how the
repository splits them, and how the pieces find each other.

## The pieces

| Root                   | Creates                                                                                  | State                                        | Guides |
| ---------------------- | ---------------------------------------------------------------------------------------- | -------------------------------------------- | ------ |
| `terraform/bootstrap/` | the S3 bucket for the other roots' state                                                 | **local** (`terraform.tfstate`, git-ignored) | 01     |
| `terraform/infra/`     | VPC, EKS cluster, system node group, access entries, addons, ECR, GitHub OIDC roles      | S3: `infra/terraform.tfstate`                | 02–05  |
| `terraform/platform/`  | inside the cluster: LB Controller, Karpenter, Envoy Gateway, gp3, observability, Argo CD | S3: `platform/terraform.tfstate`             | 06–10  |
| `terraform/account/`   | the optional cost guardian: budget, anomaly monitor, two Lambda functions                | **local**                                    | 11     |

| Shared building blocks                | Used by                                                   | Explained in |
| ------------------------------------- | --------------------------------------------------------- | ------------ |
| `terraform/modules/node-role`         | infra (system nodes), platform (Karpenter)                | 03           |
| `terraform/modules/pod-identity-role` | infra (addons), platform (LB Controller, Karpenter)       | 04           |
| `<root>/modules/*`                    | only that root                                            | each guide   |
| `*/charts/*` (local Helm charts)      | platform: objects of CRDs (NodePool, Gateway, AppProject) | 07, 08, 10   |

## The picture

```mermaid
flowchart TB
    subgraph LOCAL["your machine (local state)"]
        BOOT["bootstrap<br/>S3 state bucket"]
        ACC["account (optional)<br/>cost guardian"]
    end
    subgraph S3["S3 state bucket"]
        INFRA["infra<br/>VPC · EKS · nodes · access · addons · ECR · CI roles"]
        PLAT["platform<br/>LB Controller · Karpenter · Gateway · gp3<br/>(+ observability, Argo CD)"]
    end
    BOOT -- "bucket name → backend.hcl" --> INFRA
    BOOT -- "bucket name → backend.hcl" --> PLAT
    INFRA -- "cluster_name → platform tfvars<br/>the cluster itself (data source)" --> PLAT
    ACC -. "watches the costs of everything,<br/>independent of the others" .-> INFRA
```

**Build order:** `bootstrap → infra → platform`. **Destroy order:** the reverse. The `account` root has its own life
cycle (months): `scripts/cost-guardian.sh`, never `apply-all.sh` or `teardown.sh`.

## The code

### Why the platform is a separate root

The `helm` and `kubernetes` providers must log in to a cluster. In a single root they would have to be configured
before the cluster exists: chicken and egg. So the platform root looks the cluster up **by name**, and it must exist:

`terraform/platform/providers.tf`

```hcl
data "aws_eks_cluster" "this" {
  name = var.cluster_name
}

locals {
  cluster_auth = {
    host                   = data.aws_eks_cluster.this.endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)
    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", var.cluster_name, "--region", var.region]
    }
  }
}

provider "kubernetes" {
  host                   = local.cluster_auth.host
  cluster_ca_certificate = local.cluster_auth.cluster_ca_certificate
  exec {
    api_version = local.cluster_auth.exec.api_version
    command     = local.cluster_auth.exec.command
    args        = local.cluster_auth.exec.args
  }
}

provider "helm" {
  kubernetes = local.cluster_auth # helm provider 3.x: an attribute (object), not a block
}
```

- `data "aws_eks_cluster"` reads the endpoint and the CA certificate of a cluster that **another** root created.
  Until infra is applied, this data source fails: the platform root can only be `validate`d.
- `exec` runs `aws eks get-token` before every request: a fresh, 15-minute token made from **whoever runs Terraform
  right now** (me locally). No stored kubeconfig, no long-lived token. The same login as `kubectl` (md 7.1).
- That identity needs an **access entry** in the cluster (guide 03). Without one: `Unauthorized` (401).

### How the roots pass values to each other

There is no `terraform_remote_state` between the roots: each value crosses by the simplest safe route.

| Value                  | From                                   | To                                    | How                                                                     |
| ---------------------- | -------------------------------------- | ------------------------------------- | ----------------------------------------------------------------------- |
| state bucket name      | `bootstrap` output `state_bucket_name` | `infra`, `platform` backends          | `apply-all.sh` writes `backend.hcl`; `init -backend-config=backend.hcl` |
| cluster name           | `infra` (`<project>-eks`)              | `platform` variable `cluster_name`    | in `terraform/platform/terraform.tfvars` (the same formula)             |
| VPC, cluster SG        | the cluster itself                     | `platform` (LB Controller, Karpenter) | `data.aws_eks_cluster.this.vpc_config[0]…`                              |
| project, owner, region | every tfvars                           | every root                            | repeated on purpose; `apply-all.sh` checks that they match              |

Reading values from the cluster (not from another state) means the platform root needs **no read access to the infra
state**: a smaller blast radius, and one less thing that can be out of date.

### The same two tags everywhere

`terraform/infra/main.tf` (the platform root has the same `locals`)

```hcl
locals {
  cluster_name = "${var.project_name}-eks"

  # The same two tags as the provider's default_tags, for what is NOT created by Terraform itself
  resource_tags = {
    Project = var.project_name
    Owner   = var.owner
  }
}
```

`terraform/infra/providers.tf`

```hcl
provider "aws" {
  region = var.region
  default_tags {
    tags = {
      Project   = var.project_name
      Owner     = var.owner
      ManagedBy = "terraform"
      Component = "infra"
    }
  }
}
```

- `default_tags` reach **only what Terraform creates**. A load balancer made by the LB Controller, an instance made by
  Karpenter or the node group, a volume made by the EBS CSI driver: they come from someone else's API calls.
- So `resource_tags` is passed **explicitly** to every creator (guides 03, 04, 06, 07). In a shared AWS account this
  is how the teardown and the cost guardian find **your** resources, and nobody else's.

### How the roots are wired inside

`terraform/infra/main.tf` (shortened)

```hcl
module "network" {
  source       = "./modules/network"
  cluster_name = local.cluster_name                  # for the subnet tags Karpenter and the LB Controller look for
  # …
}

module "eks" {
  source             = "./modules/eks"
  private_subnet_ids = module.network.private_subnet_ids   # module output → module input = the order
  resource_tags      = local.resource_tags
  # …
}

module "ecr" { source = "./modules/ecr" … }

module "github_oidc" {
  source              = "./modules/github-oidc"
  ecr_repository_arns = module.ecr.repository_arns         # the push role may push only to these
  # …
}
```

`terraform/platform/main.tf` (shortened)

```hcl
module "lb_controller" {
  source = "./modules/lb-controller"
  vpc_id = data.aws_eks_cluster.this.vpc_config[0].vpc_id
  # …
}

module "karpenter" {
  source = "./modules/karpenter"
  count  = var.enable_karpenter ? 1 : 0        # the whole module exists or not
  # …
}

module "observability" {
  source     = "./modules/observability"
  count      = var.enable_observability ? 1 : 0
  depends_on = [module.karpenter, kubernetes_storage_class_v1.gp3]
}

module "gitops" {
  source     = "./modules/gitops"
  count      = var.enable_gitops ? 1 : 0
  depends_on = [module.karpenter]
}
# plus gateway.tf (Envoy Gateway, the public Gateway) and storage.tf (gp3)
```

- **A module output used as an input** is how Terraform learns the order: the cluster comes after the network.
- **`count` on a whole module** switches 10+ resources with one variable. The address gets an index:
  `module.karpenter[0].<output>`.
- **`depends_on` on a module** waits for every resource in it. Used where there is no reference to follow: the
  observability stack needs Karpenter nodes and the gp3 StorageClass, but refers to neither.

## Permissions in this part

Every identity of the platform, and which guide builds it. The "bridge" column is md 6.

| Identity                                    | Bridge                            | Mechanism                                | Guide  |
| ------------------------------------------- | --------------------------------- | ---------------------------------------- | ------ |
| you, running Terraform and `kubectl`        | AWS → Kubernetes                  | IAM user / role + **access entry**       | 03     |
| the EKS control plane                       | Kubernetes → AWS                  | **cluster role** (`eks.amazonaws.com`)   | 03     |
| system nodes, Karpenter nodes               | both ways                         | **node role** + `EC2_LINUX` access entry | 03, 07 |
| VPC CNI, EBS CSI driver                     | pod → AWS                         | **Pod Identity**                         | 04     |
| LB Controller, Karpenter controller         | pod → AWS (+ RBAC from the chart) | **Pod Identity**                         | 06, 07 |
| GitHub Actions (plan, apply, ECR push)      | outside → AWS                     | **OIDC federation**                      | 05     |
| Envoy Gateway, Prometheus, Alloy, Argo CD   | pod → Kubernetes only             | ServiceAccount + **RBAC**, no IAM        | 08–10  |
| the cost guardian's functions and schedules | AWS service → AWS                 | **service roles**                        | 11     |

## Check it

```bash
# which roots have a state, and how big
terraform -chdir=terraform/bootstrap state list | wc -l
terraform -chdir=terraform/infra state list | wc -l          # needs backend.hcl (after apply-all.sh)
terraform -chdir=terraform/platform state list | wc -l

# the values that cross between the roots
terraform -chdir=terraform/bootstrap output -raw state_bucket_name
terraform -chdir=terraform/infra output -raw cluster_name
grep cluster_name terraform/platform/terraform.tfvars

# every root is valid on its own (no AWS call)
for r in bootstrap infra platform account; do (cd terraform/$r && terraform init -backend=false -input=false >/dev/null && terraform validate); done
```

Expected: a few lines in bootstrap, many in infra and platform (`state list` also lists the `data` sources, so the
numbers are higher than the plan's `N to add`: 6, 54 and 39 resources in live test 1); the cluster name the same in
the two places; `Success!` four times.

## When it fails

| Symptom                                                                       | Meaning                                                                              |
| ----------------------------------------------------------------------------- | ------------------------------------------------------------------------------------ |
| platform `plan`: `couldn't find resource` / reading `aws_eks_cluster` fails   | the cluster does not exist yet (or `cluster_name` is wrong): apply infra first       |
| `Backend configuration changed` / `Backend type changed from "s3" to "local"` | the override was copied back by a teardown: `terraform init -reconfigure` (guide 01) |
| a platform `plan` says `Unauthorized`                                         | your current AWS identity has no access entry (guide 03)                             |
| resources without `Project` / `Owner` in the tagging API                      | something created them that did not get `resource_tags` (live test 1, problem 4)     |

## More

- `docs/notes.md`: "Phase 0" (the roots), "Structure and shared modules".
- `docs/eks-jogosultsagok.md`: 1 (the two worlds), 6 (the bridges), 13 (the template's permission plan), 13.2 (the structure).
