# 04. EKS addons and Pod Identity

## The problem

A cluster with nodes is not yet a working cluster: pods need IP addresses (the CNI), DNS (CoreDNS), Service routing
(kube-proxy), volumes (the EBS CSI driver) and metrics (metrics-server). Some of these call **AWS** APIs, so they need
AWS rights: the fourth bridge of md 6, **a pod gets its own IAM role**. And they must come in the right order, which
no `terraform plan` can show.

## The pieces

| Piece                          | Where                                          | Role                                                              |
| ------------------------------ | ---------------------------------------------- | ----------------------------------------------------------------- |
| the addon lists, in two groups | `terraform/infra/modules/eks/addons.tf`        | before the nodes / after the nodes                                |
| the addon versions             | same (`data "aws_eks_addon_version"`)          | the newest one for our Kubernetes version                         |
| the addon roles                | `terraform/infra/modules/eks/pod_identity.tf`  | which addon gets which AWS policy                                 |
| the shared role module         | `terraform/modules/pod-identity-role`          | trust + role + policies (+ association); used 4 times in the repo |
| the Pod Identity agent         | the `eks-pod-identity-agent` addon (DaemonSet) | hands out the credentials on every node                           |

| Addon                    | Calls AWS? | Gets                                     | Group            |
| ------------------------ | ---------- | ---------------------------------------- | ---------------- |
| `eks-pod-identity-agent` | yes        | nothing extra (the node role is enough)  | before the nodes |
| `vpc-cni` (`aws-node`)   | **yes**    | **own role:** `AmazonEKS_CNI_Policy`     | before the nodes |
| `kube-proxy`             | no         | –                                        | before the nodes |
| `coredns`                | no         | –                                        | after the nodes  |
| `aws-ebs-csi-driver`     | **yes**    | **own role:** `AmazonEBSCSIDriverPolicy` | after the nodes  |
| `metrics-server`         | no         | –                                        | after the nodes  |

## The picture

How a pod gets its AWS credentials with Pod Identity:

```mermaid
sequenceDiagram
    participant Pod as pod (ServiceAccount aws-node)
    participant Agent as eks-pod-identity-agent<br/>(on the same node)
    participant Auth as EKS Auth API
    participant STS as AWS (role ...-vpc-cni)
    Pod->>Agent: AWS SDK: AWS_CONTAINER_CREDENTIALS_FULL_URI
    Agent->>Auth: AssumeRoleForPodIdentity (the pod's ServiceAccount token)
    Auth->>Auth: is there an association?<br/>cluster + kube-system + aws-node → role
    Auth->>STS: assume the role (trust: pods.eks.amazonaws.com)
    STS-->>Agent: temporary credentials
    Agent-->>Pod: credentials (refreshed automatically)
```

The order of creation:

```mermaid
flowchart LR
    C[cluster] --> B["1. before the nodes<br/>pod identity agent · vpc-cni · kube-proxy<br/>(DaemonSets: ready with 0 nodes)"]
    B --> N["2. node group<br/>(nodes start WITH a CNI → Ready)"]
    N --> A["3. after the nodes<br/>coredns · ebs-csi · metrics-server<br/>(Deployments: need a node)"]
```

## The code

### The shared `pod-identity-role` module

Every Pod Identity role in the repository comes from this module: the two addon roles here, the LB Controller
(guide 06), the Karpenter controller (guide 07), and later the project's apps.

`terraform/modules/pod-identity-role/main.tf`

```hcl
data "aws_iam_policy_document" "assume_role" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]     # the EKS Pod Identity service
    }
  }
}

resource "aws_iam_role" "this" {
  name               = var.name
  assume_role_policy = data.aws_iam_policy_document.assume_role.json
}

# Customer managed policies: created here, one per map key
resource "aws_iam_policy" "this" {
  for_each    = var.permissions.policies
  name        = "${var.name}-${each.key}"
  description = "Pod Identity role ${var.name}: ${each.key}"
  policy      = each.value
}

resource "aws_iam_role_policy_attachment" "custom" {
  for_each   = aws_iam_policy.this
  role       = aws_iam_role.this.name
  policy_arn = each.value.arn
}

# Existing policies (e.g. AWS managed): only attached
resource "aws_iam_role_policy_attachment" "managed" {
  for_each   = var.permissions.managed_policy_arns
  role       = aws_iam_role.this.name
  policy_arn = each.value
}

# Bridge 4: this ServiceAccount in this namespace gets this role
resource "aws_eks_pod_identity_association" "this" {
  count           = var.association == null ? 0 : 1
  cluster_name    = var.association.cluster_name
  namespace       = var.association.namespace
  service_account = var.association.service_account
  role_arn        = aws_iam_role.this.arn
}
```

`terraform/modules/pod-identity-role/variables.tf` (the types)

```hcl
variable "permissions" {
  type = object({
    policies            = optional(map(string), {})   # name => JSON: created here
    managed_policy_arns = optional(set(string), [])   # existing ARNs: only attached
  })
  validation {
    condition     = length(var.permissions.policies) + length(var.permissions.managed_policy_arns) > 0
    error_message = "permissions must contain at least one policy or managed_policy_arn."
  }
}

variable "association" {
  type = object({
    cluster_name    = string
    namespace       = string
    service_account = string
  })
  nullable = true        # null: the caller links the role another way (an EKS addon's own block)
}
```

- **One generic trust for every Pod Identity role.** Nothing cluster-specific in it. With IRSA the trust policy decides
  which ServiceAccount may assume the role (a `sub` condition, md 9.2); with Pod Identity the **association** decides:
  an AWS object that says "cluster + namespace + ServiceAccount → role". A trust without a condition is dangerous with
  IRSA and **normal** with Pod Identity.
- **`sts:TagSession`:** Pod Identity attaches session tags (cluster, namespace, ServiceAccount), usable in policies for
  attribute-based access (md 9.5).
- **`policies` is a map, `managed_policy_arns` a set:** `for_each` needs its **keys** at plan time. The JSON values may
  contain ARNs that are `known after apply`, the keys (`official`, `node-lifecycle`) never are. Two attachment
  resources, because merging them would put unknown ARNs into the keys.
- **`association` is one nullable object,** not a bool plus three strings: `null` means "no association", a
  half-filled one is a type error.
- **`optional(..., {})` defaults:** the refined "no defaults" rule: a neutral "nothing extra" is not hidden configuration.

### The addon roles

`terraform/infra/modules/eks/pod_identity.tf`

```hcl
locals {
  addon_pod_roles = {
    vpc-cni = {
      service_account     = "aws-node"
      managed_policy_arns = ["arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"]
    }
    ebs-csi = {
      service_account     = "ebs-csi-controller-sa"
      managed_policy_arns = ["arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"]
    }
  }
}

module "addon_role" {
  source   = "../../../modules/pod-identity-role"
  for_each = local.addon_pod_roles                     # one module instance = one role per addon

  name        = "${var.cluster_name}-${each.key}"      # e.g. my-project-eks-vpc-cni
  permissions = { managed_policy_arns = each.value.managed_policy_arns }
  association = null                                   # the addon links the role itself (below)
}
```

- **One role per addon**, never a shared one: "a role belongs to an identity, not to a permission" (md 12.2). A shared
  role would let the CNI delete EBS volumes.
- **The CNI policy is here, not on the node role** (guide 03): only the `aws-node` pods can use it.
- **The ServiceAccount names are fixed by AWS**: the addon creates `aws-node` and `ebs-csi-controller-sa`. A typo here
  means no credentials, and the plan cannot catch it (Terraform does not know which ServiceAccounts exist). Check the
  real name with `aws eks describe-addon-configuration` (below).
- **Module-level `for_each`:** one role per entry; a new addon with AWS rights is one new line in the map.

### The addons, in two groups

`terraform/infra/modules/eks/addons.tf`

```hcl
locals {
  addons_before_compute = {
    eks-pod-identity-agent = { pod_role = null }
    vpc-cni                = { pod_role = "vpc-cni" }
    kube-proxy             = { pod_role = null }
  }
  addons_after_compute = {
    coredns            = { pod_role = null }
    aws-ebs-csi-driver = { pod_role = "ebs-csi" }
    metrics-server     = { pod_role = null }
  }
}

data "aws_eks_addon_version" "this" {
  for_each           = merge(local.addons_before_compute, local.addons_after_compute)
  addon_name         = each.key
  kubernetes_version = var.kubernetes_version     # the VARIABLE: known at plan time
  most_recent        = true
}

resource "aws_eks_addon" "before_compute" {
  for_each      = local.addons_before_compute
  cluster_name  = aws_eks_cluster.this.name
  addon_name    = each.key
  addon_version = data.aws_eks_addon_version.this[each.key].version

  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  dynamic "pod_identity_association" {
    for_each = each.value.pod_role == null ? [] : [each.value.pod_role]   # 0 or 1 block
    content {
      role_arn        = module.addon_role[pod_identity_association.value].role_arn
      service_account = local.addon_pod_roles[pod_identity_association.value].service_account
    }
  }

  depends_on = [module.addon_role]     # the policy ATTACHMENTS before the pods start
}

resource "aws_eks_addon" "after_compute" {
  for_each      = local.addons_after_compute
  # ... the same, plus:
  configuration_values = each.key == "aws-ebs-csi-driver" ? jsonencode({
    controller = { extraVolumeTags = var.resource_tags }   # Project + Owner on every PVC volume
  }) : null

  depends_on = [aws_eks_node_group.system, module.addon_role]
}
```

- **Why the order matters:** `bootstrap_self_managed_addons = false` (guide 03) and no CNI policy on the node role mean
  **there is no CNI** until the `vpc-cni` addon exists. Nodes started before it stay `NotReady`. DaemonSets
  (agent, CNI, kube-proxy) are "ready" with zero nodes, so they go first; Deployments (CoreDNS, the EBS CSI controller,
  metrics-server) need a node to run on, so they go after, otherwise the addon is `DEGRADED` until Terraform times out.
- **`depends_on` sets it, both ways:** the node group depends on `before_compute`, `after_compute` on the node group.
  On destroy the order reverses: the node group goes first, the CNI after it.
- **`dynamic "pod_identity_association"`:** a nested block 0 or 1 times, the block-level version of
  `count = x ? 1 : 0`. The iterator is named after the block (`pod_identity_association.value`).
- **`depends_on = [module.addon_role]`** fixes a bug the refactor found: `role_arn` waits only for the **role**, not
  for its policy **attachment**. The CNI could start without rights.
- **`kubernetes_version = var.kubernetes_version`**, not the cluster's attribute: the variable is known at plan time,
  so the plan shows real versions instead of `known after apply`.
- **`most_recent = true`:** the template never pins a stale version; a new version shows up in the plan and is approved
  there. _Alternative:_ pinned versions in tfvars (fully predictable, tracked by hand).
- **`extraVolumeTags`:** the EBS CSI driver creates the volumes, not Terraform, so `default_tags` never reach them.
- **metrics-server needs no AWS:** it reads the kubelets. Karpenter does not use it (it works from pod **requests**);
  the HPA and `kubectl top` do.

## Permissions in this part

| Identity                            | Trust                    | AWS permissions             | Kubernetes (RBAC) | Who links them                |
| ----------------------------------- | ------------------------ | --------------------------- | ----------------- | ----------------------------- |
| `kube-system/aws-node` (VPC CNI)    | `pods.eks.amazonaws.com` | `AmazonEKS_CNI_Policy`      | from the addon    | the addon's association block |
| `kube-system/ebs-csi-controller-sa` | `pods.eks.amazonaws.com` | `AmazonEBSCSIDriverPolicy`  | from the addon    | the addon's association block |
| the Pod Identity agent              | (the node role)          | `AmazonEKSWorkerNodePolicy` | from the addon    | –                             |
| CoreDNS, kube-proxy, metrics-server | –                        | none                        | from the addon    | –                             |

**The sensitive permission** is not on any of these roles: it is `eks:CreatePodIdentityAssociation` (+ `iam:PassRole`),
held by whoever runs Terraform. With it, anyone could give any Pod Identity role to any ServiceAccount. My code
**uses** this right, it does not grant it (md 4.6).

**The credential chain** (md 6.2): the SDK in a pod looks for credentials in order: environment variables, then the
Pod Identity URI, then IMDS. If the association is missing or misspelled, it falls through to IMDS, and the hop limit
of guide 03 makes that a fast timeout instead of a silent use of the node role.

## Check it

```bash
# which ServiceAccount an addon uses, and which policy AWS recommends for it
VER=$(aws eks describe-addon-versions --addon-name aws-ebs-csi-driver --kubernetes-version <v> \
  --query 'addons[0].addonVersions[0].addonVersion' --output text)
aws eks describe-addon-configuration --addon-name aws-ebs-csi-driver --addon-version "$VER" --query podIdentityConfiguration

# after apply
aws eks list-pod-identity-associations --cluster-name <cluster> --namespace kube-system
aws eks describe-addon --cluster-name <cluster> --addon-name vpc-cni --query 'addon.{status:status,health:health}'
kubectl -n kube-system get pods
kubectl -n kube-system exec ds/aws-node -c aws-node -- env | grep AWS_CONTAINER_CREDENTIALS_FULL_URI   # Pod Identity is in
kubectl top nodes                                                                                     # metrics-server answers
```

## When it fails

| Symptom                                                     | Meaning                                                                                        |
| ----------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| nodes `NotReady`, "cni plugin not initialized"              | no CNI: the addon is missing, came after the nodes, or its role / association is wrong         |
| an addon `DEGRADED`, Terraform waits until the timeout      | a Deployment addon came before the node group                                                  |
| a PVC `Pending`, the EBS CSI controller logs `AccessDenied` | the driver's role or association is wrong (if the event says "no storage class", see guide 08) |
| `AWS_CONTAINER_CREDENTIALS_FULL_URI` missing in a pod       | no association for its ServiceAccount, or the pod started before it: `rollout restart`         |
| a pod's AWS call times out                                  | no Pod Identity credentials → the SDK tries IMDS → hop limit 1                                 |

## More

- `docs/notes.md`: "Phase 3: Addons and Pod Identity", "Structure and shared modules" (`pod-identity-role`),
  "The order of the next phases, and metrics-server".
- `docs/eks-jogosultsagok.md`: 6.2 (credential chain), 9.2–9.7 (IRSA vs Pod Identity, addons and IAM, common errors), 12.2 (a role per identity), 13.3 (the shared building blocks).
- **In the projects** (what the four applications did with it, what their live tests found):
  [who may do what in AWS](../the-projects-as-examples.md#who-may-do-what-in-aws-guides-04-05).
