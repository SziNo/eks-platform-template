# Check questions

Questions per topic, from the easy to the tricky. Try to answer before you open the answer. Questions marked
**(build)** were asked while the platform was being built; the others were written for these guides.

Each topic links its guide; the answers point to the code.

## Contents

1. [The big picture and the roots](#1-the-big-picture-and-the-roots)
2. [The state bucket and the backend](#2-the-state-bucket-and-the-backend)
3. [The network](#3-the-network)
4. [The cluster, the nodes, access](#4-the-cluster-the-nodes-access)
5. [Addons and Pod Identity](#5-addons-and-pod-identity)
6. [ECR and GitHub OIDC](#6-ecr-and-github-oidc)
7. [The LB Controller and the Gateway](#7-the-lb-controller-and-the-gateway)
8. [Karpenter](#8-karpenter)
9. [Storage and metrics](#9-storage-and-metrics)
10. [Observability](#10-observability)
11. [GitOps](#11-gitops)
12. [The cost guardian](#12-the-cost-guardian)
13. [CI/CD](#13-cicd)
14. [The scripts](#14-the-scripts)
15. [Scaling](#15-scaling)
16. [Lessons from the third project](#16-lessons-from-the-third-project)
17. [The basics](#17-the-basics): start here if you are new, after [00-foundations.md](../00-foundations.md)

---

## 1. The big picture and the roots

Guide: `infrastructure/00-big-picture.md`

**1.1** Why can the `helm` and `kubernetes` providers not live in the same root as the EKS cluster?

<details><summary>Answer</summary>

A provider is configured before any resource is created, and these two must connect to the cluster (endpoint, CA
certificate, a token). In one root they would need the cluster before it exists: chicken and egg. So the platform
root looks up an **existing** cluster with `data "aws_eks_cluster"`; until infra is applied, it can only be `validate`d.

</details>

**1.2** The platform root needs the VPC ID and the cluster security group. Why does it read them from the cluster
(`data.aws_eks_cluster.this.vpc_config[0]`) and not from the infra state (`terraform_remote_state`)?

<details><summary>Answer</summary>

The platform root then needs no read access to the infra state (a smaller blast radius), and the value is always the
**real** one, never a stale output. The only value that crosses by hand is the cluster name (in the platform tfvars),
and `apply-all.sh` checks that it equals the infra output.

</details>

**1.3** `default_tags` are set on every provider. Why is `resource_tags` passed to the EKS module, the LB Controller
and Karpenter as well?

<details><summary>Answer</summary>

`default_tags` reach only what **Terraform** creates. Instances launched by the node group, volumes made by the EBS CSI
driver, load balancers made by the LB Controller, nodes made by Karpenter: they come from someone else's API calls.
Each creator gets the tags explicitly (`tag_specifications`, `extraVolumeTags`, `defaultTags`, `EC2NodeClass.spec.tags`),
so the teardown and the cost guardian can find **our** resources in a shared account.

</details>

**1.4** What does `count` on a whole module give you, and how does a reference to it change?

```hcl
module "karpenter" {
  source = "./modules/karpenter"
  count  = var.enable_karpenter ? 1 : 0
}
```

<details><summary>Answer</summary>

One variable switches 15+ resources on or off, without a `count` on each of them. The module becomes a list:
references need an index, `module.karpenter[0].<output>`.

</details>

**1.5 (build)** With `enable_observability = false`, does the plan show anything from the observability module?

<details><summary>Answer</summary>

Nothing: `count = 0` creates no instance of the module, so no namespace, password, Secret or release. The `random`
provider is in the lock file, but creates nothing. The root output `grafana_admin_password` is `null`.

</details>

**1.6 (build)** Why does the `gitops` object variable need a value even when `enable_gitops = false`?

<details><summary>Answer</summary>

It has no `default` (the rule: no defaults in root variables), so it is required, and its validations run either way.
With `count = 0` nothing uses it. The benefit: switching on is one line in the tfvars; nobody has to work out what
else is needed.

</details>

---

## 2. The state bucket and the backend

Guide: `infrastructure/01-bootstrap-state.md`

**2.1** Why is the bucket name `<project>-tfstate-<account_id>-<region>`?

<details><summary>Answer</summary>

S3 bucket names are global across **all** AWS accounts: the account ID makes it unique, the region separates two
regions of the same project. The `project_name` validation (3–20 characters) keeps it under 63 characters.

</details>

**2.2** The bucket policy lists two resources. What would happen without the second one?

```hcl
resources = [
  aws_s3_bucket.tfstate.arn,
  "${aws_s3_bucket.tfstate.arn}/*",
]
```

<details><summary>Answer</summary>

The first is the bucket (e.g. `ListBucket`), the second its **objects** (e.g. `GetObject` on the state file). Without
`/*` the Deny would not cover the objects: reading the state file over HTTP would not be denied.

</details>

**2.3** The policy denies `"*"` (everyone). Why does `block_public_policy = true` not refuse it?

<details><summary>Answer</summary>

`block_public_policy` blocks policies that **allow** public access. A policy that only **denies** makes nothing public.

</details>

**2.4** Why can a `backend "s3"` block not take `bucket = var.state_bucket`?

<details><summary>Answer</summary>

The backend is read before everything else, even before variables: Terraform must know where the state is before it
can do anything. So the block holds what is the same everywhere (`key`, `use_lockfile`, `encrypt`), and
`init -backend-config=backend.hcl` gives the rest (partial configuration). It also keeps the account ID out of a
public repository.

</details>

**2.5** Why does the read-only CI plan role have `s3:PutObject` on `*.tflock`?

<details><summary>Answer</summary>

`use_lockfile = true` makes even a `plan` write a `.tflock` object next to the state. The role may write the lock
files only, never the state itself.

</details>

**2.6** What does `backend_override.tf` do, and why must you never `apply` while it exists?

<details><summary>Answer</summary>

`*_override.tf` files are loaded last and replace blocks of the same name: here the `backend "s3"` becomes
`backend "local"`, so plans work without a bucket. The real state is in S3: a local apply would create everything a
second time, next to the real resources, with a state nobody else sees.

</details>

**2.7** `prevent_destroy` protects the bucket. How does `teardown.sh` delete it without editing the code?

<details><summary>Answer</summary>

`prevent_destroy` cannot take a variable, but an override file can change lifecycle arguments. The script writes a
temporary `zz_teardown_override.tf` with `prevent_destroy = false` and `force_destroy = true`, applies it to the
bucket (`-target`), destroys, and removes the file (a `trap` removes it even on failure).

</details>

---

## 3. The network

Guide: `infrastructure/02-network.md`

**3.1** What does `cidrsubnet("10.0.0.0/16", 4, 1)` return, and why is there a `+ 1` in the private subnets' formula?

<details><summary>Answer</summary>

`10.0.16.0/20`: four extra bits make `/20` blocks, number 1 is the second one. Block 0 (`10.0.0.0/20`) holds all the
small public `/24` subnets; the `+ 1` starts the private ones after it, so the two never overlap.

</details>

**3.2** Why are the private subnets so much bigger than the public ones?

<details><summary>Answer</summary>

With the VPC CNI every **pod** gets a real VPC IP address. A small subnet runs out of addresses long before the nodes
run out of CPU. The public subnets hold only NAT gateways and load balancers.

</details>

**3.3** Why are the subnets keyed by AZ name (`for_each` over a map) and not created with `count`?

<details><summary>Answer</summary>

With `count`, removing an item from the middle shifts every later index, and Terraform destroys and recreates those
subnets. With AZ names as keys, `aws_subnet.private["eu-west-1b"]` keeps its address forever.

</details>

**3.4** A pod shows `ImagePullBackOff`. The event says `i/o timeout`. Which gate (md 2), and what is the likely cause?

<details><summary>Answer</summary>

The **network** gate: a timeout means no route (a missing NAT gateway or route), or a security group. An IAM problem
would say `AccessDenied` (the node role without ECR pull).

</details>

**3.5** Nobody tells Karpenter "use these subnets". How does it find them?

<details><summary>Answer</summary>

By the tag `karpenter.sh/discovery = <cluster name>` on the private subnets (and on the cluster security group). The
`EC2NodeClass` selects subnets with that tag. The LB Controller does the same with `kubernetes.io/role/elb` and
`kubernetes.io/role/internal-elb`.

</details>

**3.6** `single_nat_gateway = true` saves two NAT gateways. What is the risk?

<details><summary>Answer</summary>

Every private subnet routes through the NAT in the first AZ: if that AZ fails, no private subnet reaches the internet
(no image pulls, no AWS API calls). One NAT per AZ limits a failure to its own AZ.

</details>

---

## 4. The cluster, the nodes, access

Guide: `infrastructure/03-eks-cluster.md`

**4.1** `kubectl get pods` answers "You must be logged in to the server (Unauthorized)". What is missing? And what if
it says "… is forbidden: User … cannot list resource"?

<details><summary>Answer</summary>

401 Unauthorized: there is **no access entry** for your current IAM identity (check `aws sts get-caller-identity`, then
`aws eks list-access-entries`). 403 Forbidden: the entry exists, but its **access policy** or scope is too weak.

</details>

**4.2** Why is `bootstrap_cluster_creator_admin_permissions = false`, and why is the admin list not built from
`data "aws_caller_identity"`?

<details><summary>Answer</summary>

With `true`, whoever runs the first apply becomes admin through an entry Terraform does not manage (hidden, outside the
state). With `aws_caller_identity`, whoever runs Terraform would become the admin. A fixed list from the tfvars makes
every admin visible and deliberate.

</details>

**4.3** What do `http_tokens = "required"` and `http_put_response_hop_limit = 1` protect, and why are both needed?

<details><summary>Answer</summary>

They keep **pods** away from the node role's credentials in IMDS. IMDSv2 needs a session token; with hop limit 1 the
token response cannot reach a container (one hop further than the node). With IMDSv1 allowed, a pod could read the
metadata without a token, and the hop limit would not help.

</details>

**4.4** A pod's Pod Identity association has a typo. Without the hop limit, what would happen? With it?

<details><summary>Answer</summary>

The SDK falls through its credential chain to IMDS. Without the hop limit it would **silently** use the node role (too
wide rights, nobody notices). With it, the call times out: a fast, visible failure.

</details>

**4.5** Why must `AmazonEKS_CNI_Policy` never be on the node role? How does the code enforce it?

<details><summary>Answer</summary>

On the node role, every pod on the node could use it if the IMDS protection ever changed. The VPC CNI has its own Pod
Identity role. The `node-role` module's `extra_policy_arns` validation refuses it, so the "fix" someone might try for
`NotReady` nodes fails at `validate`.

</details>

**4.6** The managed node group needs no access entry in our code, Karpenter's nodes do. Why?

<details><summary>Answer</summary>

EKS creates the `EC2_LINUX` access entry for a managed node group by itself. For self-managed nodes (Karpenter's)
nobody does: without it the kubelet gets 401 and the node never becomes `Ready`, while the instance runs and costs.

</details>

**4.7** The node group references `module.node_role.role_arn`. Why does it also need `depends_on = [module.node_role]`?

<details><summary>Answer</summary>

`role_arn` waits only for the **role**, not for its policy **attachments**. With the whole module as a dependency, the
policies are attached before the first node starts, and on destroy they stay until the last node is gone.

</details>

**4.8** Why is the control plane log group created by Terraform before the cluster?

<details><summary>Answer</summary>

If EKS created it, its retention would be "never expire", it would not be in the state, and a destroy would leave it
behind, still billed.

</details>

---

## 5. Addons and Pod Identity

Guide: `infrastructure/04-addons-pod-identity.md`

**5.1** With IRSA a trust policy without a `sub` condition is dangerous. With Pod Identity the trust has no condition
at all. Why is that safe?

```hcl
principals {
  type        = "Service"
  identifiers = ["pods.eks.amazonaws.com"]
}
```

<details><summary>Answer</summary>

With IRSA the trust policy is what decides which ServiceAccount may assume the role. With Pod Identity the
**association** (an AWS object: cluster + namespace + ServiceAccount → role) decides it; the trust only says "the Pod
Identity service". Creating associations is the sensitive right (`eks:CreatePodIdentityAssociation` + `iam:PassRole`).

</details>

**5.2** Why are `vpc-cni`, `kube-proxy` and the Pod Identity agent created **before** the node group, and CoreDNS and
the EBS CSI driver **after** it?

<details><summary>Answer</summary>

Without the CNI there are no pod networks: nodes started before it stay `NotReady`. The first group are DaemonSets,
"ready" with zero nodes. The second group are Deployments: they need a node, or the addon is `DEGRADED` until the
Terraform timeout. A plan cannot show this order; `depends_on` sets it.

</details>

**5.3** What does this block do, and what is the `count` equivalent?

```hcl
dynamic "pod_identity_association" {
  for_each = each.value.pod_role == null ? [] : [each.value.pod_role]
  content {
    role_arn = module.addon_role[pod_identity_association.value].role_arn
  }
}
```

<details><summary>Answer</summary>

It creates the nested block 0 times (no role) or once (with the role key as its value). It is the block-level version
of `count = x ? 1 : 0`. The iterator is named after the block: `pod_identity_association.value`.

</details>

**5.4** Why does the addon version data source use `var.kubernetes_version` and not `aws_eks_cluster.this.version`?

<details><summary>Answer</summary>

The variable is known at plan time, so the plan shows the real addon versions. The cluster attribute is `known after
apply` on the first run, so the data source would be read only during apply, and every version would show as unknown.

</details>

**5.5** Why does the `pod-identity-role` module take `policies` as a map and `managed_policy_arns` as a set, with two
attachment resources?

<details><summary>Answer</summary>

`for_each` needs its **keys** at plan time. The map's keys (`official`, `node-lifecycle`) are static even if the JSON
values contain unknown ARNs; the set's values are static ARNs. Merging both into one `for_each` would put the ARNs of
policies created in the same apply (unknown) into the keys.

</details>

**5.6** A pod has no `AWS_CONTAINER_CREDENTIALS_FULL_URI`, though the association exists. Why?

<details><summary>Answer</summary>

Credentials are set up when a pod is **created**: the pod started before the association. `kubectl rollout restart`
fixes it. This is why the controllers' Helm releases `depends_on` their role module.

</details>

---

## 6. ECR and GitHub OIDC

Guide: `infrastructure/05-ecr-github-oidc.md`

**6.1** Why are the repositories `IMMUTABLE`, and what does it force on the CI?

<details><summary>Answer</summary>

A pushed tag can never be overwritten: what was deployed is exactly what is in the registry. The CI must use a unique
tag per build: the commit SHA, never `latest`.

</details>

**6.2** Which condition makes this trust policy safe? What if it were missing?

```hcl
condition {
  test     = "StringEquals"
  variable = "token.actions.githubusercontent.com:sub"
  values   = ["repo:my-org@123456/my-repo@987654321:pull_request"]
}
```

<details><summary>Answer</summary>

`sub` limits the role to this repository and situation. Without it, **any repository on GitHub** with a token for
`sts.amazonaws.com` could assume the role. Without the `aud` condition, a token meant for another service would work.

</details>

**6.3** Live test 1: `Not authorized to perform sts:AssumeRoleWithWebIdentity`. The role trusted
`repo:my-org/my-repo:pull_request`. What did GitHub send, and why is GitHub's way safer?

<details><summary>Answer</summary>

The immutable subject: `repo:my-org@<id>/my-repo@<id>:pull_request`. The numeric ids never repeat, so a renamed, or
deleted-and-recreated repository with the old name cannot get in. Lesson: check a value the other side decides
against the source (`gh api …/oidc/customization/sub`).

</details>

**6.4** The apply job uses `environment: production`. Why is its role's `sub` `…:environment:production` and not
`…:ref:refs/heads/main`?

<details><summary>Answer</summary>

With an environment, GitHub writes the environment into `sub`, not the branch. That is also why the plan and push jobs
must **not** use an environment: their roles trust `…:pull_request` and `…:ref:refs/heads/main`.

</details>

**6.5** The apply role is `AdministratorAccess`. What protects it?

<details><summary>Answer</summary>

The trust (this repo, this environment) and the environment's settings on GitHub: a required reviewer, only `main` may
deploy, no admin bypass. Any branch could put `environment: production` into a workflow; the branch rule stops it.

</details>

**6.6** Why is `ecr:GetAuthorizationToken` on `"*"` in an otherwise narrow policy?

<details><summary>Answer</summary>

It has no resource-level scoping: the login token is account-wide by design. The push actions themselves are limited
to our repositories' ARNs.

</details>

---

**6.7 (build)** A project pushes its images to GHCR and sets `ecr_repositories = []`. Why did the `ecr-push` policy
need a change, and why does the role stay?

<details><summary>Answer</summary>

With no repositories the policy's second statement would have an empty resource list, which IAM refuses at apply.
The policy now has `count = 0` then. The role stays with no rights: the scripts and the CI secrets expect its ARN,
and a role with no policy can do nothing. A `moved` block keeps an existing environment's policy (the resource got
a `count`, so its address got `[0]`).

</details>

## 7. The LB Controller and the Gateway

Guides: `infrastructure/06-lb-controller.md`, `infrastructure/08-gateway-storage-metrics.md`

**7.1** The LB Controller needs rights in two worlds. Which, and where does each come from?

<details><summary>Answer</summary>

Kubernetes: watch Services, Ingresses, Gateway objects (RBAC, from the chart). AWS: create load balancers, target
groups, security group rules (an IAM role with Pod Identity, the official policy, our code).

</details>

**7.2** Why are `region` and `vpcId` given as Helm values?

<details><summary>Answer</summary>

The controller would read them from IMDS, but the hop limit keeps pods away from IMDS: it would time out and never
start.

</details>

**7.3** What does this condition allow, and what does it prevent?

```json
"Condition": { "Null": { "aws:ResourceTag/elbv2.k8s.aws/cluster": "false" } }
```

<details><summary>Answer</summary>

The action is allowed only on resources that **carry** the controller's cluster tag (`Null: false` = the tag is
present). The controller can change or delete only its own load balancers, never someone else's.

</details>

**7.4** Envoy Gateway creates an NLB but has no IAM role. How?

<details><summary>Answer</summary>

It creates a `LoadBalancer` Service with annotations (`aws-load-balancer-type: external`, target type `ip`, scheme).
The LB Controller sees the annotations and creates the NLB with **its** role.

</details>

**7.5** Why `allowedRoutes: from: Selector` and not `All`?

<details><summary>Answer</summary>

With `All`, any namespace could attach an HTTPRoute to the public entry point and hijack a path. With the selector, only
namespaces labelled `gateway-access=true` can. A permission that lives in a Gateway API object, not in RBAC.

</details>

**7.6** Live test 1: the VPC delete waited 12 minutes for two security groups. Why, and how does the teardown prevent it?

<details><summary>Answer</summary>

The LB Controller deletes the NLB's security groups a little **after** the NLB; the platform destroy removed the
controller before that. Now the teardown deletes the Gateways while the controller runs and waits until the load
balancers and the tagged security groups are gone. Wait for the result, not for the command.

</details>

---

## 8. Karpenter

Guide: `infrastructure/07-karpenter.md`

**8.1** Why does Karpenter run on the system node group?

<details><summary>Answer</summary>

It cannot run on nodes it launches itself: if its own node were consolidated away, nothing would launch a new one.

</details>

**8.2** What does this statement prevent?

```hcl
statement {
  actions   = ["iam:PassRole"]
  resources = [module.node_role.role_arn]
  condition {
    test     = "StringEquals"
    variable = "iam:PassedToService"
    values   = ["ec2.amazonaws.com"]
  }
}
```

<details><summary>Answer</summary>

Whoever starts an instance with a role effectively has that role's rights. Karpenter may pass **only** its node role,
and only to EC2. Without the limit it could start an instance with an admin role.

</details>

**8.3** Why six policies instead of one?

<details><summary>Answer</summary>

A managed policy can be at most 6144 characters; all 18 statements in one would exceed it. Only the **apply** fails
(`LimitExceeded`): neither `validate` nor `plan` can see it. Split by responsibility, like the official template.

</details>

**8.4** Why is the NodePool in a local Helm chart and not a `kubernetes_manifest`?

<details><summary>Answer</summary>

`kubernetes_manifest` checks the CRD at plan time, but the CRD is installed by the Karpenter release in the same apply,
so the first plan fails. `helm_release` does not check CRDs at plan time.

</details>

**8.5** What is `limits` in the NodePool for?

<details><summary>Answer</summary>

A cost ceiling for all nodes of the pool: a broken Deployment cannot launch unlimited EC2; the extra pods stay Pending.

</details>

**8.6** Does Karpenter need metrics-server? Why (not)?

<details><summary>Answer</summary>

No: it reacts to Pending pods by their **requests**, and consolidation counts requests too. The HPA and `kubectl top`
need metrics-server.

</details>

**8.7** Why does `teardown.sh` delete the NodePools and wait before `terraform destroy`?

<details><summary>Answer</summary>

Karpenter's instances are not in any state. Deleting a NodePool does not wait for them; if the controller went first,
they would keep running, cost money, and block the VPC delete.

</details>

**8.8 (build)** Live test 2: the NodePool allows spot, yet both Karpenter nodes were on-demand, and nothing failed.
Why?

<details><summary>Answer</summary>

The account had no `AWSServiceRoleForEC2Spot`. Karpenter's policy may not create a service-linked role (by design), so
`CreateFleet` failed for spot with `AuthFailure.ServiceLinkedRoleCreationNotPermitted`, and Karpenter fell back to
on-demand. The error was only in Karpenter's log. Fix: create the role once; `apply-all.sh` checks it.

</details>

**8.9 (build)** Why does the NodePool exclude `nano`, `micro` and `small`?

<details><summary>Answer</summary>

The VPC CNI allows only 4-11 pods on them, and six DaemonSets take a pod on every node. Karpenter counts only the
DaemonSets that exist when it launches a node: in live test 2 Alloy, created later, found no room ("Too many pods").

</details>

**8.10 (build)** You edit `charts/karpenter-nodes/templates/nodepool.yaml`, and `terraform plan` says "no changes".
Why, and what does the template do about it?

<details><summary>Answer</summary>

The helm provider sees a LOCAL chart's change only through a new `version` in `Chart.yaml`. `helm.tf` puts the SHA-1
of all chart files into the values (`chartHash`), so any edit changes the values and the plan shows an upgrade.

</details>

---

## 9. Storage and metrics

Guide: `infrastructure/08-gateway-storage-metrics.md`

**9.1** Live test 1: a PVC stayed `Pending` with "no storage class is set". The EBS CSI driver worked. What was missing?

<details><summary>Answer</summary>

A **default** StorageClass. The EBS CSI driver creates none, and newer EKS no longer marks `gp2` as default. The file
`storage.tf` existed, but empty.

</details>

**9.2** Why `WaitForFirstConsumer`?

<details><summary>Answer</summary>

An EBS volume lives in one AZ. With `WaitForFirstConsumer` it is created when the pod is scheduled, in that pod's AZ;
`Immediate` could put it where the pod can never run.

</details>

**9.3** `reclaim_policy = "Delete"`: what is the risk, and when would you choose `Retain`?

<details><summary>Answer</summary>

Deleting the PVC deletes the data. Good for a test platform (no forgotten, billed volumes); for a production database,
`Retain` protects the data from an accidental PVC delete.

</details>

**9.4** Why is metrics-server always on, without a toggle?

<details><summary>Answer</summary>

An HPA without it silently never scales, and it is one small pod with no AWS rights.

</details>

---

## 10. Observability

Guide: `infrastructure/09-observability.md`

**10.1 (build)** What happens if a root output of a sensitive value lacks `sensitive = true`?

<details><summary>Answer</summary>

Terraform stops: "Output refers to sensitive values". The sensitivity cannot be lost on the way; printing a secret
must be a deliberate decision.

</details>

**10.2 (build)** Why is Grafana reached with a port-forward and not through an HTTPRoute on the public Gateway?

<details><summary>Answer</summary>

Grafana is an admin login that sees the whole cluster. On the internet it would need TLS, a domain, brute-force
protection. A port-forward goes through the Kubernetes API with your credentials: whoever reaches it already has
cluster access.

</details>

**10.3 (build)** Why does Alloy not read the logs from the node's `/var/log/pods`, as most guides show?

<details><summary>Answer</summary>

Bottlerocket's SELinux keeps containers out of the host's files, even as root, unless privileged. Alloy reads the logs
through the Kubernetes API (`loki.source.kubernetes`), with one RBAC right (`pods/log`), no hostPath.

</details>

**10.4 (build)** Why is `monitoring` not deleted in teardown step 2, together with the project namespaces?

<details><summary>Answer</summary>

It belongs to the platform: Terraform created it and deletes it in step 5, in the right order (the releases first,
the namespace last), while the EBS CSI driver still runs. Deleted early, the state would still list it, and the
operator's finalizers could hang if the operator went at the same time.

</details>

**10.5 (build)** Why does teardown step 6 wait for volumes in `available,deleting`, not only `available`?

<details><summary>Answer</summary>

Deleting a volume takes a while: it is `deleting` for some seconds. Filtering only `available` would return an empty
list too early, and the script would not wait for the deletion to finish.

</details>

**10.6** Why `serviceMonitorSelectorNilUsesHelmValues: false`?

<details><summary>Answer</summary>

By default Prometheus watches only the ServiceMonitors of its own Helm release. With `false` it picks up every one,
a project's too, without a special label.

</details>

**10.7** kube-state-metrics only exports metadata. Why is its `list secrets` right still a risk?

<details><summary>Answer</summary>

A `list` returns the Secrets' **content**, not only their names. Whoever takes over its pod can read every Secret with
its ServiceAccount. Its `secrets` collector can be switched off in a stricter cluster.

</details>

**10.8** Why are the Loki labels only `namespace`, `pod`, `container`, `app`?

<details><summary>Answer</summary>

Loki indexes only the labels; every distinct label value is a new stream. Many labels with many values make it slow
and big.

</details>

**10.9 (build)** Why do Alloy and node-exporter get `priorityClassName: system-node-critical`?

<details><summary>Answer</summary>

A node agent must run on every node. On a full node a pod with a higher priority evicts a lower one, and Karpenter
finds the evicted app pod a new place. Without it, Alloy stayed `Pending` on a small node in live test 2.

</details>

---

**10.10 (build)** A project ships its Grafana dashboard as a ConfigMap in its app's folder. What does the platform
need for Grafana to show it, and why is that not a security gap?

<details><summary>Answer</summary>

Grafana's sidecar must search every namespace (`sidecar.dashboards.searchNamespace: ALL`); by default it loads only
`monitoring`, where Argo CD may not write. A dashboard is only a view: it reads the same data sources, which already
see the whole cluster, so a dashboard in any namespace shows nothing new.

</details>

## 11. GitOps

Guide: `infrastructure/10-gitops-argocd.md`

**11.1 (build)** With `selfHeal`, someone runs `kubectl scale --replicas=3` on a Deployment that git describes with 1
replica. What happens?

<details><summary>Answer</summary>

Within seconds the Application is `OutOfSync`, and `selfHeal` applies git again: back to 1. For a Deployment scaled by
an HPA, `replicas` must be left out of git, or the two fight.

</details>

**11.2 (build)** Why does Argo CD need no AWS role, unlike the LB Controller and Karpenter?

<details><summary>Answer</summary>

It only reaches a public git repository and the Kubernetes API (with its own ServiceAccount). Images are pulled by the
node's kubelet with the node role.

</details>

**11.3 (build)** You delete the folder `k8s/apps/backend` in git. What happens in the cluster?

<details><summary>Answer</summary>

The ApplicationSet no longer finds the folder and deletes the `backend` Application; its finalizer
(`resources-finalizer.argocd.argoproj.io`, the Argo CD 3 name) deletes everything it deployed, within a few minutes
(the generator reads git every 3 minutes). The `backend` namespace stays, empty: both checked in live test 2.

</details>

**11.4 (build)** Why is pushing images with the tag `latest` not enough with GitOps?

<details><summary>Answer</summary>

Git does not change, so Argo CD sees nothing to sync; and nobody knows which version runs, no rollback. With the SHA in
the manifest every version is a commit, and `git revert` rolls back.

</details>

**11.5 (build)** Why is the `argocd_admin_password_command` output not sensitive, while `grafana_admin_password` is?

<details><summary>Answer</summary>

The Argo CD output is a **command**, not the password: it works only for someone with cluster access. The Grafana
output **is** the password. A needless `sensitive` would hide the command (`(sensitive value)`).

</details>

**11.6 (build)** What if the teardown deleted only the project namespaces, not the ApplicationSet?

<details><summary>Answer</summary>

`selfHeal` would recreate the namespaces with their PVCs and routes at once. After the platform destroy they would be
orphaned (the NLB and its security groups blocking the VPC delete), and the Applications' finalizers would hang the
`argocd` namespace.

</details>

**11.7 (build)** With a private repository, which check of smoke test 8 fails, and which passes?

<details><summary>Answer</summary>

"Argo CD answers" passes (the server runs without the repo). The ApplicationSet check fails: `ErrorOccurred = True`,
"authentication required".

</details>

**11.8 (build)** The AppProject is enforced by Argo CD, not by Kubernetes. What follows for the `argocd` namespace?

<details><summary>Answer</summary>

Whoever can use Argo CD's ServiceAccount or create Applications there directly bypasses the AppProject. So nobody but
the platform admins gets access to the `argocd` namespace.

</details>

**11.9** Why does the template use an ApplicationSet instead of the "app of apps" pattern?

<details><summary>Answer</summary>

In app of apps, each Application YAML in git chooses its own `project:`; `project: default` (no limits) bypasses every
rule. The ApplicationSet fixes `project: project` in the platform's template; git holds only plain manifests.

</details>

**11.10 (build)** Live test 2: every app failed with `resource :Namespace is not permitted in project project`. Why
does the AppProject now allow `Namespace` objects, and what closes the gap this opens?

<details><summary>Answer</summary>

`CreateNamespace` is a sync task like any other, so an empty `clusterResourceWhitelist` denied it. The gap: for
cluster-wide objects Argo CD checks only the kind, so a `monitoring` Namespace manifest could take over `monitoring`,
and `prune` would later delete it. A ValidatingAdmissionPolicy (`namespace-guard.yaml`) lets the API server refuse any
change of a platform namespace by Argo CD's ServiceAccounts.

</details>

**11.11 (build)** A folder is deleted from git; its Application gets a `deletionTimestamp` and stays "Deleting"
forever, with no error and no event. What was wrong in live test 2, and how do you see it?

<details><summary>Answer</summary>

The finalizer name: Argo CD 3 knows `resources-finalizer.argocd.argoproj.io`; the old `resources-finalizer.argoproj.io`
is ignored silently. The names a running version knows are in the controller binary (`grep -ao` inside the pod). The
teardown removes stuck finalizers after 3 minutes, with a warning.

</details>

**11.12 (build)** How do you test the namespace guard without changing anything?

<details><summary>Answer</summary>

`kubectl label ns monitoring x=1 --dry-run=server --as=system:serviceaccount:argocd:argocd-application-controller`:
`--dry-run=server` runs the whole admission chain without saving, `--as` asks as Argo CD. Expected: `Forbidden`; the
same for an app's namespace, or without `--as`: allowed.

</details>

---

**11.13 (build)** The second project's app failed its first sync: its ExternalSecret could not read the database
secret, because RDS was still being built. RDS was ready 10 minutes later, but the app stayed failed. Why, and what
changed in the template?

<details><summary>Answer</summary>

Automated sync does not try a failed sync of the same commit again by itself, and Argo CD's default retry (5 tries in
a few minutes) had run out long before RDS was ready. Only a new commit or a sync by hand would have helped. The
ApplicationSet now sets `retry` (10 tries, 10 s doubling up to 3 minutes, about 20 minutes in all), so a first sync
that waits on Terraform heals by itself.

</details>

**11.14** Why do the `pod-security.kubernetes.io/enforce: restricted` labels come from the ApplicationSet's
`managedNamespaceMetadata`, and not from a `Namespace` manifest in the app's folder?

<details><summary>Answer</summary>

The AppProject forbids `Namespace` objects in git, and whatever is in git, an app's author can change. Set by the
platform, a project cannot lower its own level: a pod that asks for root or privilege escalation is refused at
creation.

</details>

**11.15** A project installs the External Secrets operator with its own Terraform, into `external-secrets`. What could
a folder `k8s/apps/external-secrets/` do, and how is it stopped?

<details><summary>Answer</summary>

Argo CD would make an Application that deploys into the operator's namespace: it could replace or break the
operator, which reads every secret of the project. `gitops.extra_denied_namespaces = ["external-secrets"]` adds the
namespace to the AppProject's deny list and to the namespace guard, like the platform's own namespaces.

</details>

## 12. The cost guardian

Guide: `infrastructure/11-cost-guardian.md`

**12.1** Why is the cost guardian a separate root with a local state?

<details><summary>Answer</summary>

It must warn when the environment is gone or should be. Inside `infra` the teardown would delete it with what it
guards; its state in the state bucket would be deleted by every teardown.

</details>

**12.2** In a member account `aws ce list-cost-allocation-tags` says `AccessDenied`, though the policy simulator said
`allowed`. Why?

<details><summary>Answer</summary>

The simulator sees IAM (and Organization policies), not the services' own rules: a member account cannot manage cost
allocation tags. Hence `cost_scope = "region"`. A real read call decides.

</details>

**12.3 (build)** The scripts check the cost guardian with its local state. Why is that enough, and when is it wrong?

<details><summary>Answer</summary>

It is always installed by `cost-guardian.sh` from this machine. It is wrong if it was installed from another machine
(a false warning), or its resources were deleted in the console (a false "installed"). So the scripts only print a
message.

</details>

**12.4 (build)** What if `cost_guardian_installed` had no `2> /dev/null`, on a new machine without a state file?

<details><summary>Answer</summary>

The script would not stop (the `jq` error is inside an `if` condition, where `set -e` does not apply), but `jq` would
print a confusing error. The redirect hides it.

</details>

**12.5 (build)** Why does `teardown.sh` only print `info` about a running guardian, and not offer to destroy it?

<details><summary>Answer</summary>

It has its own life cycle (`cost-guardian.sh`). It is most useful exactly when the environment is gone; a tired "y"
in the teardown would switch the protection off.

</details>

**12.6** Why does the scheduler's role trust have `aws:SourceAccount`?

<details><summary>Answer</summary>

`scheduler.amazonaws.com` works for every AWS customer. The condition lets the service assume the role only on behalf
of **our** account's schedules: the confused deputy protection.

</details>

**12.7** The AI summary's model failed in the live test, yet the mail was useful. Why?

<details><summary>Answer</summary>

The numbers come from Cost Explorer; the model only writes the text. A model error costs only the text: the mail had
the real table and the error message.

</details>

**12.8** Why does the Bedrock permission need two ARNs?

<details><summary>Answer</summary>

An inference profile (`eu.…`) routes the request to any region of its geography. `InvokeModel` is needed on the
profile and on the model behind it, in every region (`foundation-model/*` region). The second ARN has a condition,
`bedrock:InferenceProfileArn` equal to our profile: the model may be called only through the profile, never directly.

</details>

---

## 13. CI/CD

Guides: `ci-cd/01-how-to-think.md`, `ci-cd/02-the-workflows.md`, `ci-cd/03-worked-example.md`

**13.1** Why does the PR workflow have no `paths:` filter, while the apply workflow has one?

<details><summary>Answer</summary>

The PR checks are required by the ruleset: a required check that never starts blocks the PR forever. The apply is not a
required check, so it can skip README-only changes.

</details>

**13.2** Why is a running apply never cancelled (`cancel-in-progress: false`)?

<details><summary>Answer</summary>

A cancelled apply can leave half-created resources and a stuck state lock. A newer run waits instead.

</details>

**13.3** What is wrong here, and how is it fixed?

```yaml
- run: echo "Building ${{ github.event.head_commit.message }}"
```

<details><summary>Answer</summary>

Template injection: the commit message is attacker-controlled text pasted into a shell script before it runs. Pass it
through `env:` and use `"$MESSAGE"` in the script.

</details>

**13.4** Why is the action pinned like this?

```yaml
- uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
```

<details><summary>Answer</summary>

A tag (`v7`) can be moved to other code; a commit SHA cannot. The comment shows the version, and Dependabot updates both.

</details>

**13.5** The plan job is skipped for forks and Dependabot. Why does that not block their PRs?

<details><summary>Answer</summary>

A skipped required check counts as success. Forks get no OIDC token and no secrets (and must not); Dependabot's runs
cannot read secrets either.

</details>

**13.6** GitHub masks secrets in logs. Why does the workflow still register the IPs and e-mails of the tfvars one by
one with `::add-mask::`?

<details><summary>Answer</summary>

GitHub masks a secret only as the exact whole string. The secret is the whole tfvars file; the IP inside
`["1.2.3.4/32"]` would be printed unmasked.

</details>

**13.7** A CI job should bump the image tag in `k8s/apps/backend/` after a push. Why can it not just `git push` to
`main`?

<details><summary>Answer</summary>

The ruleset requires a pull request with green checks for `main`. The job opens a PR (and may auto-merge it). A PR
created with the workflow's own token does not trigger other workflows: real setups use a GitHub App token.

</details>

**13.8** Why is the platform root not applied by CI?

<details><summary>Answer</summary>

It needs the Kubernetes API, and the EKS endpoint accepts only your IP (a GitHub runner has a random one). Opening the
endpoint or adding runner IPs per job was rejected; so the platform is applied locally, and the apply role has no
cluster access.

</details>

---

**13.9 (build)** `kubectl kustomize k8s/apps/x | kubeconform ...` went green, though a file the kustomization lists
was missing from git. Why, and what is the fix?

<details><summary>Answer</summary>

GitHub's default shell is `bash -e` without `pipefail`: a pipeline's result is the LAST command's. kustomize failed,
kubeconform got an empty input, found nothing wrong and exited 0. `defaults.run.shell: bash` on the job runs every
step with `-o pipefail`, so the failing kustomize fails the step.

</details>

## 14. The scripts

Guides: `scripts/01-bash-and-common.md`, `scripts/02-the-scripts.md`

**14.1** What do `-e`, `-u` and `-o pipefail` each prevent?

<details><summary>Answer</summary>

`-e`: going on after a failed command. `-u`: a typo'd variable silently becoming empty. `pipefail`: `a | b` succeeding
although `a` failed.

</details>

**14.2** Why does this not stop the script under `set -e`?

```bash
value=$(kubectl get --raw "/api/v1/…" 2> /dev/null || true)
```

<details><summary>Answer</summary>

`|| true` makes the whole command succeed: a failed lookup becomes an empty value, and the script decides what to do
with it (e.g. `fail_test`).

</details>

**14.3** `confirm` is `[[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]`. What happens on a plain Enter, and why is it designed so?

<details><summary>Answer</summary>

The regex does not match: the function returns false, meaning **no**. A tired Enter never applies or deletes anything.

</details>

**14.4** Why does `tf_apply` plan to a file and then `apply tfplan`, instead of `apply -auto-approve`?

<details><summary>Answer</summary>

What you saw and approved is exactly what is applied. A second `apply` would plan again, and could differ.

</details>

**14.5** What does this loop do, and why is it the most important pattern of the scripts?

```bash
for _ in $(seq 1 40); do
  [ -z "$(lbc_load_balancers)$(lbc_security_groups)" ] && break
  sleep 15
done
```

<details><summary>Answer</summary>

It waits up to 10 minutes until the LB Controller's load balancers and security groups are gone. Controllers work
asynchronously: the command returns before the result exists. Wait for the result, not for the command.

</details>

**14.6** Why does `smoke-test.sh` use `fail_test` and not `fail` for a failed test?

<details><summary>Answer</summary>

`fail` stops the script; `fail_test` records the failure and goes on, so every test runs and the summary shows all of
them. The exit code at the end says whether everything passed.

</details>

**14.7** Why is the teardown's confirmation "type the project name", while `apply-all.sh` asks `y/N` per root?

<details><summary>Answer</summary>

The teardown runs 20+ minutes unattended: one deliberate confirmation covers it. Typing the name, not `y`, prevents
destroying the wrong project. `apply-all.sh` shows a plan per root, worth reading before each apply.

</details>

**14.8** `github-ci-secrets.sh` sets `CI_AWS_ENABLED=true` as its very last step. Why last?

<details><summary>Answer</summary>

If anything before it failed (a missing output, a `gh` error), the AWS jobs stay off instead of running with half the
secrets.

</details>

**14.9** How does `apply-all.sh` know that CI plans with an old copy of the tfvars, if a secret can never be read back?

<details><summary>Answer</summary>

The upload also stores the file's SHA-256 as a repository variable. `apply-all.sh` hashes the local file and compares.

</details>

**14.10 (build)** Live test 2 cost 1.52 USD. The NAT gateway hours were 0.43 USD of it, the NAT traffic another
0.44 USD. Where did the traffic come from, and why does `cost-estimate.sh` print it apart from the hourly cost?

<details><summary>Answer</summary>

From the container images: every pod's image comes from the internet through a NAT gateway, again after every node
replacement. It is paid per GB, once per build, not per hour: added to the hourly total it would make a long run look
too expensive and a short one too cheap.

</details>

**14.11 (build)** One NAT gateway instead of three: what does it save, and what does it cost?

<details><summary>Answer</summary>

~0.11 USD an hour (0.048 for the gateway + 0.005 for its public IPv4, twice). The price: the private subnets of the
other zones lose their internet access if that one zone fails. Fine for a test environment, not for production.

</details>

## 15. Scaling

Guide: `infrastructure/13-scaling.md`

**15.1 (build)** "With Karpenter there is no need for an HPA." True?

<details><summary>Answer</summary>

No: they work on two levels. The HPA changes the number of pods; Karpenter adds a node only when a pod is Pending.
Without an HPA the pod count never changes, so Karpenter never gets a reason to add a node. Without Karpenter the
HPA's new pods stay Pending when the fixed nodes are full.

</details>

**15.2** The HPA shows `TARGETS <unknown>/70%` and never scales. The two usual causes?

<details><summary>Answer</summary>

A container without a CPU request (the 70 % is a percent of the request, so there is nothing to divide by), or
metrics-server not answering (`kubectl top pods`). Every container counts, a sidecar too.

</details>

**15.3** Why must `replicas` be left out of a Deployment that an HPA scales?

<details><summary>Answer</summary>

Every `kubectl apply` or Argo CD sync would write the manifest's number back, and the HPA would change it again: the
count jumps at every deploy. And removing the field from a live Deployment that was applied with it sets it to 1 for
a moment: `kubectl apply edit-last-applied` first.

</details>

**15.4** Four pods run at 105 % of their CPU request, the target is 70 %. How many pods does the HPA want?

<details><summary>Answer</summary>

`ceil(4 × 105 / 70) = ceil(6) = 6`, if `maxReplicas` allows it and the `behavior` lets it go that fast.

</details>

**15.5** Why does the example scale up fast but down slowly?

<details><summary>Answer</summary>

A spike must be answered at once; a drop may be a pause. Scaling down at once makes the count flap with a load that
comes and goes, and with it Karpenter's nodes (started and stopped again, each with its own boot time and cost). The
300 s window takes the highest recommendation of the last five minutes.

</details>

**15.6 (build)** `enable_karpenter = false`: what happens to an app whose pods have `nodeSelector: node-role: apps`?

<details><summary>Answer</summary>

They stay Pending for ever: only Karpenter's NodePool labels nodes `node-role: apps`; the system nodes are
`node-role: system`. Without Karpenter the selector must go, the apps share the system nodes, and their number is
fixed (`desired_size`): nothing scales the nodes.

</details>

**15.7 (build)** Karpenter, Cluster Autoscaler, EKS Auto Mode: one sentence each on when you would pick it.

<details><summary>Answer</summary>

Karpenter: changing loads and many pod shapes, cost first (any instance type, spot, consolidation). Cluster
Autoscaler: a few known node shapes in managed node groups, or a team that already runs it. Auto Mode: a team that
wants to run apps and let AWS run the nodes and the core add-ons, for a fee on every instance.

</details>

**15.8** Adding the Cluster Autoscaler to this template: which Terraform line is easy to forget, and why?

<details><summary>Answer</summary>

`lifecycle { ignore_changes = [scaling_config[0].desired_size] }` on the managed node group. The autoscaler changes
the desired size; without the line every `terraform apply` sets it back to the tfvars' number.

</details>

**15.9 (build)** The example's spread has `maxSkew: 1` by `kubernetes.io/hostname`. The HPA runs 6 pods on 2 nodes.
Is something wrong?

<details><summary>Answer</summary>

No. `maxSkew: 1` means a node may hold at most one pod more than the emptiest node: 3 + 3 is even. It is not "one
pod per node" (that would be a required pod anti-affinity, which would also cap the pods at the node count). The
example's comment said "never two pods on one node" until the second project's load test showed 3 + 3.

</details>

**15.10 (build)** One apps node runs, the Deployment has 2 replicas and the hostname spread with `maxSkew: 1` and
`DoNotSchedule`, but no `minDomains`. Where do the pods go?

<details><summary>Answer</summary>

Both onto the one node. The scheduler computes the skew only over the nodes that exist: with one node, that node is
also the emptiest, so 2 - 2 = 0 and the rule is kept. No pod waits, so Karpenter starts nothing. `minDomains: 2`
counts the emptiest as 0 while there are fewer than 2 nodes: the second pod waits and Karpenter adds a node.

</details>

**15.11 (build)** After a load test the HPA is back at 2 pods, but the four Karpenter nodes are still there 8 minutes
later, with `consolidateAfter: 1m`. Is consolidation broken?

<details><summary>Answer</summary>

Probably not. `consolidateAfter` is when a node may first be considered; Karpenter then simulates where its pods
would go, and its default disruption budget lets it take one node at a time. In the third project the first node went
about 10 minutes after the scale-down. `kubectl get events -A | grep -i -E 'consolidat|disrupt'` shows its decisions:
"Unconsolidatable" with a reason, or "disrupting node(s)".

</details>

**15.12 (build)** Which nodes does Karpenter remove first: the oldest or the newest?

<details><summary>Answer</summary>

Neither by age: the ones cheapest to empty. In the third project the two new nodes held one API pod each, the old ones
the platform's pods (Prometheus and Loki with EBS volumes, Argo CD, External Secrets). Moving one pod disrupts less
than moving six, and a pod with an EBS volume can only go to a node in the same zone.

</details>

## 16. Lessons from the third project

**16.1 (build)** The ApplicationSet now retries a failed sync without a count limit. Why was 10 tries not enough, and
what keeps an endless retry from being a silent failure?

<details><summary>Answer</summary>

The third project's first sync passed at the 9th of 10 tries: a secret got its value only after a failed apply, and
External Secrets waited longer after every failure (128 s, 256 s, ...), so the Sync hooks waited for their Secret. Any
number can be hit. With observability on, Argo CD's metrics feed two alerts, `ArgoCdAppNotSynced` and
`ArgoCdAppUnhealthy`, after 30 minutes: a stuck app is visible. And `apply-all.sh` force-syncs the ExternalSecrets
right after the app root, so the late secret is read at once.

</details>

**16.2 (build)** An alert rule is valid PromQL, the dashboard shows the app's traffic, yet the rule never fired while
only bad tokens came in. What do you check?

<details><summary>Answer</summary>

What the metric records for the requests that should trigger it: `sum by (uri, status) (rate(...[5m]))` in Explore.
A framework that refuses a request before routing (Spring Security's 401) records a placeholder route
(`uri="UNKNOWN"`), so a filter on `uri=~"/api.*"` drops exactly those requests. The lesson: cause the problem once on a
live cluster and watch the rule go Pending, then Firing.

</details>

**16.3 (build)** Right after the teardown, the tagging API still lists instances, volumes and a user pool of the
project. Is something left?

<details><summary>Answer</summary>

Not necessarily: the tagging API forgets deleted resources hours later. Ask each service directly:
`./scripts/leftovers.sh` does it for every kind of resource, read-only, filtered on the project's names and tags. In
the third project the tagging API listed 40 entries, and every service answered "none".

</details>

**16.4 (build)** The weekly cost summary advised spot instances and explained a 0.18 USD Bedrock cost that the
project, using cents of Amazon Nova, never had. What was wrong with the input, not the model?

<details><summary>Answer</summary>

The model did not know what the platform already does (the Karpenter nodes are spot), so it gave general advice; and
with `cost_scope = "region"` the numbers are the whole region's: Cost Explorer by day put the Bedrock cost on two days
of the week before, before this project's test. Every project of the account (and other users of a shared one) is
in those numbers. The prompt now lists what the platform does, asks for advice only from the table, and says that the
numbers are the region's; the mail says it too.

</details>

---

## 17. The basics

Guide: `00-foundations.md`. For someone new: the ideas every other topic takes for granted.

**17.1** A friend asks what EKS is. Answer in two sentences, without the word "Kubernetes" in the first one.

<details><summary>Answer</summary>

EKS is an Amazon service that runs the "brain" which decides where your programs run, restarts them when they
crash, and keeps as many copies as you asked for. That brain is Kubernetes' control plane; with EKS, Amazon runs and
patches it, and you bring the machines (nodes) and the programs (pods).

</details>

**17.2** What is the difference between an image, a container and a pod?

<details><summary>Answer</summary>

An **image** is the read-only bundle (code, runtime, libraries), stored in a registry, with a tag such as the git
sha. A **container** is one running copy of an image. A **pod** is what Kubernetes runs: one or a few containers that
live and die together and share an address. Dishpatch's `api` image runs as a container inside each `api` pod.

</details>

**17.3** The projects' API runs in private subnets and has no public address. How does a browser reach it, then?

<details><summary>Answer</summary>

Through CloudFront. CloudFront is on the internet; for `/api/*` it uses a **VPC origin**: its own network
interfaces inside the project's private subnets, from where it calls the **internal** load balancer, which hands the
call to Envoy Gateway and on to the pods. The load balancer's address works only inside the VPC, so nothing on the
internet can go around CloudFront.

</details>

**17.4** Why does a private subnet need a NAT gateway, if nobody may call in?

<details><summary>Answer</summary>

Because the machines there still have to call **out**: pull container images, reach AWS APIs, download packages.
A NAT gateway lets connections go out and their answers come back, and nothing else in. It is also the most expensive
network part, which is why the template can run with one (not one per zone) for learning (`single_nat_gateway`).

</details>

**17.5** What is the difference between an IAM user and an IAM role, and which does a pod use here?

<details><summary>Answer</summary>

A **user** belongs to a person and has long-lived credentials. A **role** belongs to nobody: someone allowed by its
trust policy assumes it and gets keys that expire in minutes or hours. Pods use roles, through **Pod Identity**
(their ServiceAccount is linked to a role); the CI uses roles through **GitHub OIDC**. No program here holds a stored
key. Example: Feedback's worker calls Bedrock with a role that allows one model and nothing else.

</details>

**17.6** A Deployment says `replicas: 2`. You delete one of its pods by hand. What happens, and why?

<details><summary>Answer</summary>

A new pod starts within seconds. Kubernetes is **declarative**: the Deployment describes the wanted state (two
copies), and a controller keeps comparing it with what runs and fixing the difference. Deleting a pod changes what
runs, not what is wanted. To have one pod, change `replicas`, in git when Argo CD manages it, or Argo CD puts it
back.

</details>

**17.7** What does Terraform's state hold, and what happens if you lose it?

<details><summary>Answer</summary>

The list of everything Terraform created, with the real ids (`vpc-0abc...`) and their last known settings.
Without it Terraform believes nothing exists: a `plan` wants to create everything again (and fails on names already
taken), and a `destroy` deletes nothing, while the forgotten resources keep costing money. That is why the state is
in a versioned S3 bucket (guide 01), never on one laptop only and never in git.

</details>

**17.8** Helm or Kustomize: which one does this platform use for what?

<details><summary>Answer</summary>

Both. **Helm** installs the platform's tools from their charts (Prometheus, Argo CD, Karpenter...), driven by
Terraform, because those come as charts with hundreds of settings. **Kustomize** handles the projects' own YAML in
`k8s/apps/`: plain files plus a `kustomization.yaml`, where the deploy bot changes only the `newTag:` lines.

</details>

**17.9** Push deploy or GitOps: who has rights on the cluster in each case? Name a project for each.

<details><summary>Answer</summary>

**Push:** the pipeline changes the cluster, so it needs rights on it. Helpdesk: GitHub Actions starts CodeBuild
inside the VPC, and CodeBuild may change one namespace. **GitOps:** only Argo CD, inside the cluster, changes it; the
pipeline builds an image and gets a pull request merged into git, nothing more. Feedback, Timeledger and Dishpatch.

</details>

**17.10** Name the three kinds of telemetry and one question each answers best.

<details><summary>Answer</summary>

**Metrics:** how much and how often, over time ("is the error rate higher than yesterday?"). **Logs:** what
happened in one event, in words ("which order failed, with which error?"). **Traces:** where the time went in one
request across services ("which service made this order slow?"). Dishpatch has all three: Prometheus, Loki, Tempo.

</details>

**17.11** Why is every live test torn down the same day, and what checks that nothing is left?

<details><summary>Answer</summary>

Most parts cost per hour whether anyone uses them or not: the EKS control plane, the nodes, the NAT gateway, a
database, a cache. A forgotten platform costs more in a week than a day of testing. `teardown.sh` deletes in the
reverse order of the build, and `leftovers.sh` then looks for every kind of paid resource with the project's tags and
names; the optional cost guardian mails you if something stays.

</details>

**17.12** How does a project take the template's later fixes, and why does `git merge upstream/main` work in Dishpatch but not in
Helpdesk?

<details><summary>Answer</summary>

A merge needs a commit both histories share. Dishpatch is a **clone** of its template with the whole history, so git
knows where the two parted, and brings only what came after. Helpdesk was made with **"Use this template"**: GitHub
copied the files into a new first commit, without the history. Nothing is shared, and git refuses ("unrelated
histories"). There the new changes come as a patch: the difference between the template's commit written down in the
project's notes and the template's `main`, applied with `git apply -3`
([how](../the-projects-as-examples.md#taking-the-templates-later-changes)).

Either way conflicts are few, because a project puts its own work in **new** files (`apps/`, `terraform/app/`,
`k8s/apps/<project>/`, `docs/project-*.md`). Only files both sides edited can conflict: the README, and the scripts
that learned about the app root.

**The trap:** "no conflict, so it is right". Git compares lines, not meaning: two blocks that do the same thing in two
places merge without a word.

</details>
