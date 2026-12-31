# 03. The EKS cluster, the nodes and who may enter

## The problem

The cluster is where the two worlds of md 1 meet: AWS (IAM decides) and Kubernetes (RBAC decides). Three of the four
bridges of md 6 are built here:

1. the **EKS service** must work in our VPC → the **cluster role**;
2. the **nodes** must join the cluster and pull images → the **node role** + an `EC2_LINUX` access entry;
3. **people** (me) must use `kubectl` → **access entries** + access policies.

The fourth bridge (a pod gets an AWS role) is guide 04.

## The pieces

| Piece                     | Where                                                      | Role                                                 |
| ------------------------- | ---------------------------------------------------------- | ---------------------------------------------------- |
| cluster role              | `terraform/infra/modules/eks/iam.tf`                       | what the EKS service may do in our account           |
| control plane log group   | `terraform/infra/modules/eks/main.tf`                      | API, audit, authenticator logs, 7 days               |
| the cluster               | same                                                       | endpoint access, authentication mode, upgrade policy |
| node role                 | `terraform/modules/node-role` (shared), called in `iam.tf` | the identity of every system node                    |
| launch template           | `terraform/infra/modules/eks/node_group.tf`                | IMDSv2, hop limit 1, the image volume, tags          |
| system managed node group | same                                                       | 2 Bottlerocket `t3.medium` nodes for platform pods   |
| access entries + policies | `terraform/infra/access.tf` (the root, on purpose)         | who may enter, with which rights                     |

## The picture

```mermaid
flowchart LR
    subgraph AWS["AWS (IAM)"]
        CR["cluster role<br/>eks.amazonaws.com<br/>AmazonEKSClusterPolicy"]
        NR["node role<br/>ec2.amazonaws.com<br/>Worker · ECR pull · SSM"]
        ME["me: IAM user / role"]
    end
    subgraph K8S["Kubernetes (RBAC)"]
        CP["EKS control plane"]
        KL["kubelet on a node"]
        API["Kubernetes API"]
    end
    CP -- "1: assumes" --> CR
    KL -- "2: instance profile" --> NR
    NR -- "2: EC2_LINUX access entry<br/>(EKS creates it)" --> API
    ME -- "3: access entry +<br/>ClusterAdmin policy" --> API
```

## The code

### 1. The cluster role

`terraform/infra/modules/eks/iam.tf`

```hcl
data "aws_iam_policy_document" "cluster_assume_role" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["eks.amazonaws.com"]     # the EKS control plane
    }
  }
}

resource "aws_iam_role" "cluster" {
  name               = "${var.cluster_name}-cluster"
  assume_role_policy = data.aws_iam_policy_document.cluster_assume_role.json
}

resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}
```

- **Every IAM role has two documents** (md 4.2): the **trust** policy (WHO may assume it: here the EKS service) and
  the **permission** policies (WHAT it may do: here an AWS managed policy, only attached).
- The EKS service uses this role to create the control plane's network interfaces in our private subnets. Nobody
  else ever assumes it.

### The cluster itself

`terraform/infra/modules/eks/main.tf`

```hcl
resource "aws_cloudwatch_log_group" "cluster" {
  name              = "/aws/eks/${var.cluster_name}/cluster"   # exactly the name EKS writes to
  retention_in_days = var.cluster_log_retention_days
}

resource "aws_eks_cluster" "this" {
  name     = var.cluster_name
  version  = var.kubernetes_version
  role_arn = aws_iam_role.cluster.arn

  vpc_config {
    subnet_ids              = var.private_subnet_ids
    endpoint_private_access = true                     # nodes reach the API inside the VPC
    endpoint_public_access  = true                     # kubectl from my machine...
    public_access_cidrs     = var.public_access_cidrs  # ...but ONLY from my IP
  }

  access_config {
    authentication_mode                         = "API"   # access entries only, no aws-auth ConfigMap
    bootstrap_cluster_creator_admin_permissions = false   # no hidden admin outside the state
  }

  bootstrap_self_managed_addons = false     # vpc-cni, coredns, kube-proxy come as managed addons (guide 04)

  upgrade_policy {
    support_type = "STANDARD"               # no automatic move to the more expensive extended support
  }

  enabled_cluster_log_types = var.cluster_log_types   # api, audit, authenticator

  depends_on = [
    aws_iam_role_policy_attachment.cluster,   # the role has its policy BEFORE the cluster is created
    aws_cloudwatch_log_group.cluster,         # the log group exists before EKS starts writing
  ]
}
```

- **The log group first:** if EKS created it, its retention would be "never expire", it would not be in the state, and
  it would survive the destroy (and keep costing money).
- **`public_access_cidrs`** is validated in the root: `0.0.0.0/0` is refused. A fully private endpoint would need a
  VPN or a bastion; this is the practical middle ground (md 15.1).
- **`authentication_mode = "API"`:** who may enter is an AWS object (an access entry), visible with `aws eks
list-access-entries`. The old `aws-auth` ConfigMap was invisible from AWS, and one typo could lock everyone out (md 7.5).
- **`bootstrap_cluster_creator_admin_permissions = false`:** otherwise whoever ran the first apply would become admin
  through an entry Terraform does not know about (md 7.6).
- **Hidden dependencies:** the cluster references the role's ARN, but not the policy **attachment**. Without
  `depends_on` Terraform could create the cluster before the policy is attached, and on destroy remove the policy
  before the cluster is gone.

### 2. The node role: the shared `node-role` module

`terraform/infra/modules/eks/iam.tf`

```hcl
module "node_role" {
  source            = "../../../modules/node-role"   # terraform/modules/, shared by several roots
  name              = "${var.cluster_name}-node"
  extra_policy_arns = []                              # the system nodes need only the base policies
  access_entry      = null                            # a managed node group gets its entry from EKS
}
```

The module, explained once here (Karpenter calls it too, guide 07):

`terraform/modules/node-role/main.tf`

```hcl
locals {
  base_policy_arns = {
    worker   = "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy"          # join the cluster, Pod Identity agent
    ecr_pull = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryPullOnly" # pull images only
    ssm      = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"       # a shell on the node without SSH
  }
  # NOT here: AmazonEKS_CNI_Policy. The VPC CNI has its own Pod Identity role (guide 04).
}

data "aws_iam_policy_document" "assume_role" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]     # only EC2 instances, through an instance profile
    }
  }
}

resource "aws_iam_role" "this" {
  name               = var.name
  assume_role_policy = data.aws_iam_policy_document.assume_role.json
}

resource "aws_iam_role_policy_attachment" "base" {
  for_each   = local.base_policy_arns          # readable keys: ...attachment.base["ecr_pull"]
  role       = aws_iam_role.this.name
  policy_arn = each.value
}

resource "aws_iam_role_policy_attachment" "extra" {
  for_each   = var.extra_policy_arns           # a set: its values are the keys
  role       = aws_iam_role.this.name
  policy_arn = each.value
}

resource "aws_eks_access_entry" "this" {
  count         = var.access_entry == null ? 0 : 1
  cluster_name  = var.access_entry.cluster_name
  principal_arn = aws_iam_role.this.arn
  type          = "EC2_LINUX"                  # username system:node:<name>, group system:nodes
}
```

`terraform/modules/node-role/variables.tf` (the important parts)

```hcl
variable "extra_policy_arns" {
  type = set(string)
  validation {
    condition     = !contains(var.extra_policy_arns, "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy")
    error_message = "AmazonEKS_CNI_Policy must not be on the node role: the VPC CNI has its own Pod Identity role (md 9.6)."
  }
}

variable "access_entry" {
  type     = object({ cluster_name = string })
  nullable = true          # null = no entry (a managed node group)
}
```

- **The node role is for the kubelet and the container runtime**, not for the pods: join the cluster, pull images,
  let SSM in. Pods get their own roles (guide 04), and the IMDS hop limit keeps them away from this one (below).
- **The base list is fixed in the module:** every node role gets exactly these, and nobody can remove one by mistake
  in a tfvars. `extra_policy_arns` can only **add** (a GPU node group might need one more).
- **The validation forbids the CNI policy:** with it on the node role, every pod on the node could use it if the hop
  limit ever changed. The "fix" someone might try when nodes stay `NotReady` is blocked at `validate`.
- **`access_entry` is a nullable object:** `null` for a managed node group (EKS creates its `EC2_LINUX` entry by
  itself), `{ cluster_name }` for self-managed nodes like Karpenter's (nobody else creates it: without it the kubelet
  gets 401 and the node never becomes `Ready`). An object, not a string, so a new field later does not change the calls.
- **Why a shared module with only two callers:** the policy list must stay the same in both places.

### The launch template: protecting the node role from the pods

`terraform/infra/modules/eks/node_group.tf`

```hcl
locals {
  # Bottlerocket: /dev/xvda is the small OS volume, images go to the DATA volume /dev/xvdb
  system_data_device = startswith(var.system_node_group.ami_type, "BOTTLEROCKET") ? "/dev/xvdb" : "/dev/xvda"
}

resource "aws_launch_template" "system" {
  name_prefix = "${var.cluster_name}-system-"

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"   # IMDSv2 only: metadata needs a session token
    http_put_response_hop_limit = 1            # the token response cannot reach a container
  }

  block_device_mappings {
    device_name = local.system_data_device
    ebs {
      volume_size           = var.system_node_group.disk_size_gb
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  tag_specifications {
    resource_type = "instance"
    tags          = merge(var.resource_tags, { Name = "${var.cluster_name}-system" })
  }
  tag_specifications {
    resource_type = "volume"
    tags          = var.resource_tags
  }
}
```

- **IMDS** (the instance metadata service, `169.254.169.254`) hands out the **node role's** credentials to whoever asks
  from the instance. A container is one network hop further than the node, so with **hop limit 1** the answer never
  reaches it. **IMDSv2 (`required`)** is needed for this to work: IMDSv1 answers without a token.
- **The consequence is a feature:** a pod whose Pod Identity is broken does not silently use the node role, it fails
  fast with a timeout (md 8.4). The price: controllers that read the region or VPC from IMDS must get them as Helm
  values (guides 06, 07).
- **Two volumes on Bottlerocket:** resizing `/dev/xvda` instead of `/dev/xvdb` fails silently, the image volume just
  stays small.
- **`tag_specifications`:** the launch template gets the provider's `default_tags`, but the instances and volumes the
  node group **launches from it** get only what is in here (live test 1, problem 4).
- `name_prefix`: a new template can be created before the old one is deleted, without a name clash.

### The system node group

```hcl
resource "aws_eks_node_group" "system" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "system"
  node_role_arn   = module.node_role.role_arn
  subnet_ids      = var.private_subnet_ids
  ami_type        = var.system_node_group.ami_type     # BOTTLEROCKET_x86_64
  capacity_type   = "ON_DEMAND"                         # platform pods must not vanish like spot
  instance_types  = var.system_node_group.instance_types

  scaling_config {
    min_size     = var.system_node_group.min_size
    desired_size = var.system_node_group.desired_size
    max_size     = var.system_node_group.max_size
  }
  update_config { max_unavailable = 1 }

  launch_template {
    id      = aws_launch_template.system.id
    version = aws_launch_template.system.latest_version  # a template change rolls the nodes one by one
  }

  labels = { "node-role" = "system" }                    # platform pods select these nodes

  depends_on = [
    module.node_role,                 # every policy attached before the first node, kept until the last is gone
    aws_eks_addon.before_compute,     # the CNI exists before the nodes (guide 04)
  ]
}
```

- **Why a fixed managed group at all:** Karpenter cannot run on nodes it launches itself. The LB Controller, Karpenter,
  CoreDNS and the EBS CSI controller run here (`nodeSelector node-role=system`).
- **`t3.medium` holds at most 17 pods** (the VPC CNI limit per instance size): this is why the optional stacks run on
  Karpenter nodes (guides 09, 10).
- **`depends_on = [module.node_role]`:** `node_role_arn` waits only for the role, not for its attachments. Waiting for
  the whole module means the policies are there before the first node boots.

### 3. Access entries: who may enter

`terraform/infra/access.tf`

```hcl
locals {
  cluster_admins = { for arn in var.cluster_admin_principal_arns : arn => arn }
}

resource "aws_eks_access_entry" "admin" {
  for_each      = local.cluster_admins
  cluster_name  = module.eks.cluster_name
  principal_arn = each.value
  type          = "STANDARD"                     # a person (EC2_LINUX would be a node)
}

resource "aws_eks_access_policy_association" "admin" {
  for_each      = local.cluster_admins
  cluster_name  = module.eks.cluster_name
  principal_arn = aws_eks_access_entry.admin[each.key].principal_arn   # a reference = the entry first
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
  access_scope { type = "cluster" }
}

# Team developers: 'edit' only in their own namespaces
resource "aws_eks_access_policy_association" "editor" {
  for_each      = var.namespace_editors
  cluster_name  = module.eks.cluster_name
  principal_arn = aws_eks_access_entry.editor[each.key].principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSEditPolicy"
  access_scope {
    type       = "namespace"
    namespaces = each.value.namespaces
  }
}
```

- **Two steps, two errors** (md 7): the **access entry** is the guest list (missing → **401** Unauthorized); the
  **access policy** is what you may do inside (too weak or wrong scope → **403** Forbidden).
- **In the root, not in the module:** who may enter is a project decision, it must be visible at a glance.
- **A fixed list from tfvars**, never `aws_caller_identity` (then whoever runs Terraform would be the admin).
- **`principal_arn` through the entry** (`aws_eks_access_entry.admin[each.key].principal_arn`), not `each.value`: the
  same value, but the reference tells Terraform to create the entry first. A reference beats a `depends_on`.
- **The CI apply role is NOT an admin:** the endpoint accepts only my IP, so a GitHub runner could not reach the API
  anyway, and a role should not have rights it never uses (notes, phase 6).
- `AdministratorAccess` in IAM gives **no** rights inside the cluster: the two worlds are separate.

## Permissions in this part

| Identity           | Trust (who assumes it)                 | AWS permissions          | Kubernetes                                                | Bridge (md 6)       |
| ------------------ | -------------------------------------- | ------------------------ | --------------------------------------------------------- | ------------------- |
| cluster role       | `eks.amazonaws.com`                    | `AmazonEKSClusterPolicy` | –                                                         | 1: Kubernetes → AWS |
| node role (system) | `ec2.amazonaws.com` (instance profile) | Worker, ECR pull, SSM    | `EC2_LINUX` entry (EKS) → `system:nodes`, Node Authorizer | 2: both ways        |
| me                 | my IAM user / SSO role                 | my own IAM rights        | access entry + `AmazonEKSClusterAdminPolicy`              | 3: AWS → Kubernetes |
| a team role        | the team's IAM role                    | its own                  | access entry + `AmazonEKSEditPolicy`, namespace scope     | 3                   |

The nodes need **no RBAC**: the `EC2_LINUX` entry puts them into `system:nodes`, and the built-in Node Authorizer
gives each kubelet exactly the rights for **its own** node (md 8.3).

## Check it

```bash
aws eks describe-cluster --name <cluster> --query 'cluster.{v:version,auth:accessConfig.authenticationMode,cidrs:resourcesVpcConfig.publicAccessCidrs}'
aws eks list-access-entries --cluster-name <cluster>                 # me + the node role (type EC2_LINUX)
aws eks list-associated-access-policies --cluster-name <cluster> --principal-arn <my arn>

$(terraform -chdir=terraform/infra output -raw kubeconfig_command)
kubectl auth whoami                                                  # my IAM identity, group system:authenticated
kubectl auth can-i '*' '*' --all-namespaces                          # yes
kubectl get nodes -L node-role                                       # 2 nodes, node-role=system, Ready

# IMDS from a pod: must time out (hop limit 1)
kubectl run imds --rm -it --image=public.ecr.aws/docker/library/busybox --restart=Never -- \
  wget -T 3 -qO- http://169.254.169.254/latest/api/token || echo "blocked: as expected"
```

## When it fails

| Symptom                                                         | Meaning                                                                                                                                      |
| --------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------- |
| `kubectl`: "You must be logged in to the server (Unauthorized)" | no access entry for my **current** identity (`aws sts get-caller-identity`), or a new IP not in `public_access_cidrs` (then it is a timeout) |
| `kubectl`: "… is forbidden: User … cannot list resource …"      | an entry exists, the policy or scope is too weak                                                                                             |
| nodes `NotReady`, "cni plugin not initialized"                  | the VPC CNI addon is missing or came after the node group (guide 04)                                                                         |
| an SSO role's ARN refused by the validation                     | an access entry needs the role ARN **without** `aws-reserved/sso.amazonaws.com/` (md 7.6)                                                    |
| the log group survives a destroy                                | it was created by EKS (not by Terraform first)                                                                                               |

## More

- `docs/notes.md`: "Phase 2: EKS cluster", "Structure and shared modules" (`node-role`).
- `docs/eks-jogosultsagok.md`: 4.2 (trust vs permission), 6.1 (cluster role), 7 (access entries, 401 vs 403), 8.2–8.5 (node role, IMDS, node access entry).
- **In the projects** (what the four applications did with it, what their live tests found):
  [nodes and spot machines](../the-projects-as-examples.md#scaling-and-spot-machines-guides-07-13).
