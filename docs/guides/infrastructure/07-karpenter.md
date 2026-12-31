# 07. Karpenter: nodes on demand

## The problem

The system node group is small and fixed (guide 03). Applications need nodes that appear when there is work and
disappear when there is none, in the cheapest size that fits, spot when possible. Karpenter watches for **Pending**
pods that fit nowhere, launches an EC2 instance for them, and removes empty or underused nodes later.

That makes it the most permission-heavy component of the template: it **launches EC2 instances** and **hands them an
IAM role**, and the instances it creates are **not in any Terraform state**.

## The pieces

| Piece                                       | Where (`terraform/platform/modules/karpenter/`)                      | Role                                         |
| ------------------------------------------- | -------------------------------------------------------------------- | -------------------------------------------- |
| node role + `EC2_LINUX` access entry        | `node.tf` (shared `node-role` module)                                | the identity of the nodes Karpenter launches |
| discovery tag on the cluster SG             | `node.tf`                                                            | which security group new nodes get           |
| interruption queue + EventBridge rules      | `interruption.tf`                                                    | AWS warns before it takes a node away        |
| controller role: six policies + association | `controller.tf` (shared `pod-identity-role`)                         | what the controller may do in AWS            |
| the controller (OCI Helm chart)             | `helm.tf` (`helm_release "karpenter"`)                               | runs on the system nodes                     |
| EC2NodeClass + NodePool                     | `charts/karpenter-nodes` (local chart), `helm.tf`                    | how a node looks / which nodes and how many  |
| the switch                                  | `terraform/platform/main.tf`: `count = var.enable_karpenter ? 1 : 0` | the whole module on or off                   |

## The picture

```mermaid
flowchart TB
    P["Pending pod<br/>(no room anywhere)"] --> K["Karpenter controller<br/>SA kube-system/karpenter<br/>on a SYSTEM node"]
    K -- "Pod Identity: controller role<br/>RunInstances / CreateFleet (only with its tags)<br/>iam:PassRole (only the node role, only to EC2)" --> EC2["new EC2 instance<br/>instance profile → Karpenter node role"]
    EC2 -- "kubelet: EC2_LINUX access entry<br/>(created by US)" --> API["Kubernetes API: node Ready"]
    API --> P2["the pod is scheduled"]
    AWSEV["AWS: spot interruption, rebalance,<br/>state change, maintenance"] --> EB["EventBridge rules"] --> SQS["SQS queue"] --> K
```

## The code

### The node role and the way in

`node.tf`

```hcl
module "node_role" {
  source            = "../../../modules/node-role"     # the shared module, guide 03
  name              = "${var.cluster_name}-karpenter-node"
  extra_policy_arns = []
  access_entry = {
    cluster_name = var.cluster_name                     # THE difference from a managed node group
  }
}

resource "aws_ec2_tag" "cluster_security_group_discovery" {
  resource_id = var.cluster_security_group_id
  key         = "karpenter.sh/discovery"
  value       = var.cluster_name
}
```

- **A separate node role** from the system nodes: another group of nodes is another identity (md 8.5, 12.2).
- **The `EC2_LINUX` access entry is ours to create.** A managed node group gets it from EKS; nobody does it for
  Karpenter. Without it the instances start in EC2 (and cost money) but the kubelet gets 401: the node never appears
  in `kubectl get nodes` (md 8.3).
- **`aws_ec2_tag`** adds ONE tag to a resource someone else created (EKS made the cluster security group). Importing
  the whole SG would make Terraform and EKS fight over it.

### The interruption queue

`interruption.tf`

```hcl
resource "aws_sqs_queue" "interruption" {
  name                      = "${var.cluster_name}-karpenter"
  message_retention_seconds = 300            # a 2-minute warning is useless after 5 minutes
  sqs_managed_sse_enabled   = true
}

data "aws_iam_policy_document" "interruption_queue" {
  statement {
    sid       = "AllowEventBridgeToSend"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.interruption.arn]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com", "sqs.amazonaws.com"]
    }
  }
  statement {
    sid       = "DenyInsecureTransport"      # the same idea as the state bucket (guide 01)
    effect    = "Deny"
    actions   = ["sqs:*"]
    resources = [aws_sqs_queue.interruption.arn]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

locals {
  interruption_events = {
    spot-interruption     = { source = ["aws.ec2"],    detail-type = ["EC2 Spot Instance Interruption Warning"] }
    rebalance             = { source = ["aws.ec2"],    detail-type = ["EC2 Instance Rebalance Recommendation"] }
    instance-state-change = { source = ["aws.ec2"],    detail-type = ["EC2 Instance State-change Notification"] }
    scheduled-change      = { source = ["aws.health"], detail-type = ["AWS Health Event"] }
  }
}

resource "aws_cloudwatch_event_rule" "interruption" {
  for_each      = local.interruption_events
  name          = "${var.cluster_name}-karpenter-${each.key}"
  event_pattern = jsonencode(each.value)
}

resource "aws_cloudwatch_event_target" "interruption" {
  for_each = aws_cloudwatch_event_rule.interruption
  rule     = each.value.name
  arn      = aws_sqs_queue.interruption.arn
}
```

- **The queue policy is resource-based** (md 4.3): it lives on the queue and lets a **service principal**
  (`events.amazonaws.com`) send to it.
- **The controller reads the queue with its own role** (`AllowInterruptionQueueActions` in `controller.tf`): an
  identity-based right. Within one account one side allowing it is enough; "both sides must allow" is only across
  accounts (md 4.4).
- With a warning, Karpenter cordons and drains the node in time, instead of the pods dying suddenly.

### The controller's rights: six policies

`controller.tf` (the structure; the full file has 18 statements)

```hcl
locals {
  cluster_tag = "kubernetes.io/cluster/${var.cluster_name}"   # the "owned" tag Karpenter sets
  # ...
}

data "aws_iam_policy_document" "node_lifecycle" {
  # Creating instances only if the REQUEST puts the cluster tags on them
  statement {
    sid       = "AllowScopedEC2InstanceActionsWithTags"
    actions   = ["ec2:RunInstances", "ec2:CreateFleet", "ec2:CreateLaunchTemplate"]
    resources = local.ec2_created_resources
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/${local.cluster_tag}"
      values   = ["owned"]
    }
    condition {
      test     = "StringLike"
      variable = "aws:RequestTag/karpenter.sh/nodepool"
      values   = ["*"]
    }
    # ...
  }
  # ... terminate, tag, delete: only resources that ALREADY carry the tags (aws:ResourceTag)
}

data "aws_iam_policy_document" "iam_integration" {
  statement {
    sid       = "AllowPassingInstanceRole"
    actions   = ["iam:PassRole"]
    resources = [module.node_role.role_arn]          # ONLY the Karpenter node role
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ec2.amazonaws.com"]               # ONLY to EC2
    }
  }
  # ... create / tag / delete the instance profile made from the node role
}

module "controller_role" {
  source = "../../../modules/pod-identity-role"
  name   = "${var.cluster_name}-karpenter-controller"
  permissions = {
    policies = {
      node-lifecycle     = data.aws_iam_policy_document.node_lifecycle.json
      iam-integration    = data.aws_iam_policy_document.iam_integration.json
      eks-integration    = data.aws_iam_policy_document.eks_integration.json
      interruption       = data.aws_iam_policy_document.interruption.json
      zonal-shift        = data.aws_iam_policy_document.zonal_shift.json
      resource-discovery = data.aws_iam_policy_document.resource_discovery.json
    }
  }
  association = {
    cluster_name    = var.cluster_name
    namespace       = "kube-system"
    service_account = "karpenter"
  }
}
```

- **Scoped by tags:** Karpenter tags everything it creates (`kubernetes.io/cluster/<cluster>=owned`,
  `eks:eks-cluster-name`, `karpenter.sh/nodepool`). Creating is allowed only if the request **puts** these tags on
  (`aws:RequestTag`); terminating and deleting only if the resource **already has** them (`aws:ResourceTag`).
- **`iam:PassRole` only on the node role, only to EC2** (md 4.6): whoever launches an instance with a role effectively
  gets that role's rights. Without this limit Karpenter could start an instance with an admin role.
- **Resources it only uses** (AMIs, subnets, security groups) have no tag conditions: they are not Karpenter's.
  `Describe*` calls cannot be limited to resources: `aws:RequestedRegion` limits them to our region.
- **Six policies, not one:** a managed policy can be at most **6144 characters**. All 18 statements in one would
  exceed it, and only the **apply** would fail (`LimitExceeded`): neither `validate` nor `plan` can see it. The split
  follows the official CloudFormation template; comparing the statement names with it found two I did not know about.
- **Static map keys** (`node-lifecycle`, …): `for_each` needs the keys at plan time; the JSON values contain ARNs that
  may be `known after apply`.

### The controller and its objects

`helm.tf`

```hcl
resource "helm_release" "karpenter" {
  name       = "karpenter"
  repository = "oci://public.ecr.aws/karpenter"    # OCI: a chart stored like an image
  chart      = "karpenter"
  version    = var.chart_version
  namespace  = "kube-system"
  values = [yamlencode({
    settings = {
      clusterName       = var.cluster_name
      interruptionQueue = aws_sqs_queue.interruption.name
    }
    serviceAccount = { name = "karpenter" }        # must match the association
    controller     = { env = [{ name = "AWS_REGION", value = var.region }] }   # no IMDS for pods
    nodeSelector   = { "node-role" = "system" }    # NOT on nodes it launches itself
  })]
  depends_on = [module.controller_role]
}

locals {
  nodes_chart_dir  = "${path.module}/charts/karpenter-nodes"
  # the SHA-1 of every chart file: an edited template changes the values, so Terraform upgrades the release
  nodes_chart_hash = sha1(join("", [for f in fileset(local.nodes_chart_dir, "**") : filesha1("${local.nodes_chart_dir}/${f}")]))
}

resource "helm_release" "nodes" {
  name      = "karpenter-nodes"
  chart     = local.nodes_chart_dir                     # a local folder
  namespace = "kube-system"
  values = [yamlencode({
    chartHash      = local.nodes_chart_hash             # unused by the templates: only to trigger an upgrade
    clusterName    = var.cluster_name
    nodeRoleName   = module.node_role.role_name
    amiAlias       = var.node_pool.ami_alias
    dataVolumeSize = "${var.node_pool.data_volume_size_gb}Gi"
    tags           = var.resource_tags
    nodePool = {
      capacityTypes         = var.node_pool.capacity_types
      instanceCategories    = var.node_pool.instance_categories
      excludedInstanceSizes = var.node_pool.excluded_instance_sizes # default ["nano", "micro", "small"]
      cpuLimit              = tostring(var.node_pool.cpu_limit)
      memoryLimit           = "${var.node_pool.memory_limit_gi}Gi"
    }
  })]
  depends_on = [
    helm_release.karpenter,                        # the CRDs come with it
    module.node_role,                              # policies + access entry: new nodes can join
    aws_ec2_tag.cluster_security_group_discovery,
  ]
}
```

- **Why a local chart for the NodePool:** `kubernetes_manifest` checks the CRD already at **plan** time, but the CRD
  is installed by the Karpenter release in the **same** apply, so the first plan would fail. `helm_release` does not
  check CRDs at plan time, takes its values from Terraform, and is testable with `helm template`. The same trick is
  used for the Gateway (guide 08) and the Argo CD objects (guide 10).
- **Why `chartHash`:** the helm provider sees a change of a LOCAL chart only through a new `version` in `Chart.yaml`.
  Live test 2: an edited NodePool template planned "no changes". The hash of the files makes every edit visible.

`charts/karpenter-nodes/templates/ec2nodeclass.yaml` (shortened)

```yaml
apiVersion: karpenter.k8s.aws/v1
kind: EC2NodeClass
metadata:
  name: default
spec:
  role: {{ required "nodeRoleName is required" .Values.nodeRoleName | quote }}   # by NAME: Karpenter makes the instance profile
  amiSelectorTerms:
    - alias: {{ required "amiAlias is required" .Values.amiAlias | quote }}      # bottlerocket@latest
  subnetSelectorTerms:
    - tags:
        karpenter.sh/discovery: {{ required "clusterName is required" .Values.clusterName | quote }}
  securityGroupSelectorTerms:
    - tags:
        karpenter.sh/discovery: {{ .Values.clusterName | quote }}
  metadataOptions:
    httpTokens: required
    httpPutResponseHopLimit: 1          # the same IMDS protection as the system nodes
  blockDeviceMappings:                  # Bottlerocket: xvda = OS (4Gi), xvdb = images
    # ...
  tags:
    Name: {{ printf "%s-karpenter" .Values.clusterName | quote }}
    {{- range $key, $value := .Values.tags }}
    {{ $key }}: {{ $value | quote }}
    {{- end }}
```

`charts/karpenter-nodes/templates/nodepool.yaml` (shortened)

```yaml
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: default
spec:
  template:
    metadata:
      labels:
        node-role: apps                 # the optional stacks select these nodes
    spec:
      nodeClassRef: { group: karpenter.k8s.aws, kind: EC2NodeClass, name: default }
      requirements:
        - key: karpenter.sh/capacity-type
          operator: In
          values: {{ toJson .Values.nodePool.capacityTypes }}        # ["spot","on-demand"]
        - key: karpenter.k8s.aws/instance-category
          operator: In
          values: {{ toJson .Values.nodePool.instanceCategories }}   # ["c","m","t"]
        - key: karpenter.k8s.aws/instance-generation
          operator: Gt
          values: ["4"]
        - key: karpenter.k8s.aws/instance-size
          operator: NotIn
          values: {{ toJson .Values.nodePool.excludedInstanceSizes }} # nano, micro, small: 4-11 pods only, the DaemonSets take half
      expireAfter: 720h                 # every node replaced after 30 days: fresh AMIs
  limits:
    cpu: {{ required "nodePool.cpuLimit is required" .Values.nodePool.cpuLimit | quote }}
    memory: {{ required "nodePool.memoryLimit is required" .Values.nodePool.memoryLimit | quote }}
  disruption:
    consolidationPolicy: WhenEmptyOrUnderutilized
    consolidateAfter: 1m
```

| Object         | Answers                         | Highlights                                                                           |
| -------------- | ------------------------------- | ------------------------------------------------------------------------------------ |
| `EC2NodeClass` | **how** does a node look in AWS | the node role (by name), discovery tags, IMDSv2 hop 1, two volumes, our tags         |
| `NodePool`     | **which** nodes, **how many**   | spot + on-demand, families by requirement, no small sizes, **limits**, consolidation |

- **`limits` is a cost ceiling:** a broken Deployment asking for 100 replicas cannot launch unlimited EC2; the extra
  pods stay Pending.
- **Requirements, not instance types:** Karpenter picks the cheapest instance that fits from the allowed families, so
  new generations (live test 1: a `t8i.small`) show up by themselves.
- **`required`** is the Helm version of "no defaults": a missing value fails with our message, never installs a
  half-configured node class. `toJson` prints a list as `["a","b"]`.
- **Karpenter does not use metrics:** it reacts to pod **requests**, consolidation too.
- **No `nano`, `micro`, `small`** (live test 2): the VPC CNI allows only 4-11 pods on them, and six DaemonSets
  (aws-node, kube-proxy, ebs-csi-node, pod identity agent, node-exporter, Alloy) take half. Karpenter counts only the
  DaemonSets that exist when it launches a node, so one created later (Alloy) found no room.
- **Spot needs a service-linked role:** `AWSServiceRoleForEC2Spot`, once per account. Karpenter's policy may not
  create it, and without it Karpenter falls back to on-demand **silently** (live test 2). `apply-all.sh` checks it and
  offers to create it: `aws iam create-service-linked-role --aws-service-name spot.amazonaws.com`.
- **Drift:** change the NodePool, and Karpenter replaces the nodes that no longer match by itself. Nodes that still
  match (e.g. on-demand, still allowed) stay: `kubectl delete nodeclaims --all` replaces them.

## Permissions in this part

| Identity                   | Bridge                        | Trust                    | Can                                                                                                     |
| -------------------------- | ----------------------------- | ------------------------ | ------------------------------------------------------------------------------------------------------- |
| SA `kube-system/karpenter` | pod → AWS                     | `pods.eks.amazonaws.com` | launch / terminate its own tagged instances, pass ONE role to EC2, read the queue, read prices and AMIs |
| SA `kube-system/karpenter` | pod → Kubernetes              | –                        | pods, nodes, NodePools, NodeClaims (the chart's ClusterRole)                                            |
| Karpenter node role        | node → AWS, node → Kubernetes | `ec2.amazonaws.com`      | the base node policies; `EC2_LINUX` entry → `system:nodes`                                              |
| EventBridge                | AWS service → SQS             | –                        | `sqs:SendMessage` to this queue (resource-based policy)                                                 |

## Check it

```bash
kubectl -n kube-system get deploy karpenter                       # running on a system node
kubectl get nodepools,ec2nodeclasses
aws eks list-access-entries --cluster-name <cluster> | grep karpenter-node   # the EC2_LINUX entry

# make Karpenter work: a pod that only fits on a Karpenter node
./scripts/smoke-test.sh                                            # test 4
kubectl get nodeclaims
kubectl get nodes -L node-role,karpenter.sh/capacity-type,node.kubernetes.io/instance-type

# compare the controller policy with the official template (statement names)
curl -fsSL -o /tmp/karpenter-cfn.yaml "https://raw.githubusercontent.com/aws/karpenter-provider-aws/v<version>/website/content/en/preview/getting-started/getting-started-with-karpenter/cloudformation.yaml"
diff <(grep -oE '"?Sid"?: *"?[A-Za-z0-9]+' /tmp/karpenter-cfn.yaml | grep -oE '[A-Za-z0-9]+$' | sort -u) \
     <(grep -ohE 'sid += "[A-Za-z0-9]+"' terraform/platform/modules/karpenter/*.tf | grep -oE '"[A-Za-z0-9]+"' | tr -d '"' | sort -u)
```

## When it fails

| Symptom                                                                      | Meaning                                                                                              |
| ---------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------- |
| instances start in EC2 but no node appears                                   | the `EC2_LINUX` access entry is missing (the kubelet gets 401)                                       |
| no NodeClaim at all, the log says `AccessDenied … iam:PassRole`              | the PassRole statement names another role                                                            |
| "no subnets found" / "no security groups found"                              | the discovery tags (guide 02, `aws_ec2_tag`) do not equal the cluster name                           |
| apply: `LimitExceeded … PolicySize: 6144`                                    | a policy grew too long: split it                                                                     |
| first plan: `no matches for kind "NodePool"`                                 | `kubernetes_manifest` used for a CRD object: use the local chart                                     |
| instances keep running after a destroy, the VPC delete hangs                 | Karpenter's nodes are not in the state: delete the NodePools and wait first (`teardown.sh` step 3)   |
| only `on-demand` nodes, the log says `ServiceLinkedRoleCreationNotPermitted` | the account has no `AWSServiceRoleForEC2Spot`: create it once (`apply-all.sh` offers it)             |
| a DaemonSet pod `Pending`, "Too many pods"                                   | a small node is full: the NodePool excludes small sizes; node agents need a high `priorityClassName` |
| an edited `charts/karpenter-nodes` template: the plan shows no change        | `chartHash` missing: the helm provider sees a local chart only through `Chart.yaml`'s version        |

## More

- `docs/notes.md`: "Phase 5" (Karpenter, local Helm charts, EC2NodeClass and NodePool), "The order of the next phases, and metrics-server".
- `docs/eks-jogosultsagok.md`: 4.5 (tag conditions), 4.6 (`iam:PassRole`), 8.3 (node access entry), 8.5, 13.4 (Karpenter), 14.1.
- Guide 13: how Karpenter and an HPA work together, and the alternatives to Karpenter (Cluster Autoscaler, EKS Auto Mode, Fargate, a fixed node group).
- **In the projects** (what the four applications did with it, what their live tests found):
  [scaling and spot machines](../the-projects-as-examples.md#scaling-and-spot-machines-guides-07-13).
