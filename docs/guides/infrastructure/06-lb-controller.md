# 06. The AWS Load Balancer Controller

## The problem

Kubernetes can say "I want a load balancer" (a `Service` of type `LoadBalancer`, an `Ingress`, a Gateway), but it
cannot create one in AWS. A controller must watch these objects in **Kubernetes** and create NLBs and ALBs in **AWS**.
So it needs rights in **both** worlds: RBAC on one side, an IAM role on the other. It is the template's first platform
component, and the pattern every other controller follows.

## The pieces

| Piece                          | Where                                                                | Role                                                  |
| ------------------------------ | -------------------------------------------------------------------- | ----------------------------------------------------- |
| the official IAM policy (JSON) | `terraform/platform/modules/lb-controller/iam_policy.json`           | what the controller may do in AWS                     |
| the role + association         | `terraform/platform/modules/lb-controller/main.tf` (`module "role"`) | from the shared `pod-identity-role` module (guide 04) |
| the controller (Helm)          | same (`helm_release "this"`)                                         | 2 replicas on the system nodes                        |
| RBAC                           | comes with the chart                                                 | watch Services / Ingresses / Gateway objects          |
| the subnet tags                | the network (guide 02)                                               | which subnets a load balancer goes into               |
| the tags on what it creates    | `defaultTags` in the chart values                                    | `Project`, `Owner` on every load balancer and SG      |

## The picture

```mermaid
flowchart LR
    subgraph K8S["Kubernetes"]
        SVC["Service type LoadBalancer<br/>(e.g. Envoy's proxy, guide 08)"]
        LBC["LB Controller<br/>SA kube-system/aws-load-balancer-controller"]
    end
    subgraph AWS["AWS"]
        ROLE["role CLUSTER-aws-lbc<br/>official policy"]
        NLB["NLB + target group + security groups<br/>tag elbv2.k8s.aws/cluster=CLUSTER"]
    end
    SVC -- "watch (RBAC from the chart)" --> LBC
    LBC -- "Pod Identity" --> ROLE
    ROLE -- "create / modify / delete<br/>(only with its own tag)" --> NLB
```

## The code

`terraform/platform/modules/lb-controller/main.tf`

```hcl
locals {
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller"   # set in the chart values; must match the association
}

module "role" {
  source = "../../../modules/pod-identity-role"
  name   = "${var.cluster_name}-aws-lbc"

  permissions = {
    policies = {
      official = file("${path.module}/iam_policy.json")   # customer managed: long, versioned
    }
  }

  association = {
    cluster_name    = var.cluster_name
    namespace       = local.namespace
    service_account = local.service_account
  }
}

resource "helm_release" "this" {
  name       = "aws-load-balancer-controller"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = var.chart_version
  namespace  = local.namespace

  values = [yamlencode({
    clusterName = var.cluster_name
    region      = var.region        # IMDS is out of reach for pods (hop limit 1)
    vpcId       = var.vpc_id
    defaultTags = var.resource_tags # Project + Owner on everything it creates
    serviceAccount = {
      create = true
      name   = local.service_account
      # no eks.amazonaws.com/role-arn annotation: that would be IRSA
    }
    replicaCount = 2
    nodeSelector = { "node-role" = "system" }
  })]

  depends_on = [module.role]
}
```

- **A customer managed policy from the official JSON:** the policy is long and changes with the controller version,
  so it is a standalone object (its ARN has our account ID, not `aws`). It is downloaded for the chart's **app**
  version: chart version, app version and policy move together (commands below).
- **`file("${path.module}/…")`:** `path.module` is the folder of this module, wherever it is called from.
- **The association** says: the `aws-load-balancer-controller` ServiceAccount in `kube-system` gets this role. The
  chart creates the ServiceAccount with exactly that name.
- **`region` and `vpcId` as values:** the controller would read them from IMDS, but the hop limit (guide 03) blocks
  pods. Without them it times out and never starts.
- **`yamlencode({...})`:** values as HCL, turned into YAML, instead of many `set` entries; Terraform checks the syntax.
- **2 replicas:** the controller runs admission webhooks; a single pod down would block every Service change.
- **`depends_on = [module.role]`:** credentials are set up **when a pod is created**. If the pod started before the
  association and the policy attachment existed, it would run without AWS rights until a restart (md 9.7).

### The tag conditions in the official policy

`terraform/platform/modules/lb-controller/iam_policy.json` (one statement, shortened)

```json
{
  "Effect": "Allow",
  "Action": ["elasticloadbalancing:DeleteLoadBalancer", "elasticloadbalancing:ModifyLoadBalancerAttributes"],
  "Resource": "*",
  "Condition": {
    "Null": { "aws:ResourceTag/elbv2.k8s.aws/cluster": "false" }
  }
}
```

| Condition key               | Means                                                  |
| --------------------------- | ------------------------------------------------------ |
| `aws:RequestTag/<key>`      | the tag the **request** wants to put on a new resource |
| `aws:ResourceTag/<key>`     | the tag **already on** an existing resource            |
| `Null … "false"` / `"true"` | the tag is **present** / **missing**                   |

- The controller tags everything it creates with `elbv2.k8s.aws/cluster`, and may only **change or delete** resources
  that carry that tag: never a load balancer somebody else made.
- Other statements forbid putting that tag on an existing, untagged resource: it cannot "adopt" someone else's
  resource by tagging it (md 4.5).
- `Resource: "*"` with a condition is the common pattern when the ARNs are not known in advance.

### What happens at destroy (live test 1)

The controller deletes the NLB when the Service disappears, and the NLB's **security groups a little later**, when the
NLB's network interfaces are released. In live test 1 the platform destroy removed the controller right after the NLB:
two security groups stayed in the VPC, and the VPC delete waited for them for 12 minutes. Now `teardown.sh` deletes
the Gateways **while the controller still runs**, and waits until the load balancers and every security group tagged
`elbv2.k8s.aws/cluster=<cluster>` are gone. Wait for the result, not for the command.

## Permissions in this part

| World      | Identity                                      | Gets                                                                               | From                    |
| ---------- | --------------------------------------------- | ---------------------------------------------------------------------------------- | ----------------------- |
| Kubernetes | SA `kube-system/aws-load-balancer-controller` | watch Services, Ingresses, Gateway objects; write their status; webhooks           | the chart's ClusterRole |
| AWS        | role `<cluster>-aws-lbc` (Pod Identity)       | create load balancers, target groups, SG rules; change / delete only its own (tag) | the official policy     |

**The pattern of every controller** (md 11.1): RBAC to **see** what is wanted (Kubernetes API), an IAM role to **do**
it (AWS API). The chart brings the RBAC; the IAM role is ours. Karpenter (guide 07) is built exactly the same way.

## Check it

```bash
# the policy for the chart's app version
helm repo add eks https://aws.github.io/eks-charts && helm repo update
LBC_APP_VERSION=$(helm search repo eks/aws-load-balancer-controller --version <chart version> -o json | jq -r '.[0].app_version')
curl -fsSL "https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/${LBC_APP_VERSION}/docs/install/iam_policy.json" \
  | diff - terraform/platform/modules/lb-controller/iam_policy.json && echo "the same"

# after apply
kubectl -n kube-system get deploy aws-load-balancer-controller             # 2/2
aws eks list-pod-identity-associations --cluster-name <cluster> --namespace kube-system \
  --query 'associations[?serviceAccount==`aws-load-balancer-controller`]'
kubectl -n kube-system logs deploy/aws-load-balancer-controller | tail -20
aws elbv2 describe-load-balancers --query 'LoadBalancers[?starts_with(LoadBalancerName,`k8s-`)].[LoadBalancerName,Scheme,State.Code]' --output table
```

## When it fails

| Symptom                                                    | Meaning                                                                                   |
| ---------------------------------------------------------- | ----------------------------------------------------------------------------------------- |
| the controller pod crashes with an IMDS timeout            | `region` / `vpcId` missing from the values                                                |
| the Service stays `<pending>`, the log says `AccessDenied` | the role, its policy or the association (the ServiceAccount name!) is wrong               |
| "unable to resolve at least one subnet"                    | the subnet tags of guide 02 are missing                                                   |
| an NLB or security groups survive a destroy                | the controller was deleted before it could clean up: delete the Gateways / Services first |

## More

- `docs/notes.md`: "Phase 5" (AWS Load Balancer Controller), "Live test 1" (problem 3).
- `docs/eks-jogosultsagok.md`: 4.3 (customer managed policies), 4.5 (tag conditions), 9.7 (pods before the association), 11.1 (the controller pattern), 17.3.
- **In the projects** (what the four applications did with it, what their live tests found):
  [the way in](../the-projects-as-examples.md#the-way-in-guides-02-06-08).
