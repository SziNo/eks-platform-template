# 13. Scaling: the HPA for pods, Karpenter for nodes, and the alternatives

## The problem

More traffic needs more capacity. In Kubernetes that happens on **two levels**, and one tool cannot do both:

1. **Pods:** a Deployment runs a fixed number of pods (`replicas`) until something changes that number.
2. **Nodes:** new pods need room. If every node is full, they stay **Pending**: they exist, but run nowhere.

The platform gives the second level (Karpenter) and the measurements for the first (metrics-server). The first level
itself, the **HorizontalPodAutoscaler (HPA)**, belongs to each app: only the app knows its numbers (how many pods at
least and at most, at what load). That is why the template has an example for it, not a module.

A common misunderstanding: "with Karpenter there is no need for an HPA". The opposite: without an HPA the pod count
never changes, so Karpenter never sees a Pending pod and never adds a node. They work as a chain.

## The pieces

| Level | Tool                              | Where                                                               | Watches                                       | Changes                         |
| ----- | --------------------------------- | ------------------------------------------------------------------- | --------------------------------------------- | ------------------------------- |
| pods  | **HPA** (part of Kubernetes)      | the app's manifests: `k8s/examples/scaling/hpa.yaml`                | CPU / memory of the pods, from metrics-server | `replicas` of the Deployment    |
| -     | **metrics-server** (an EKS addon) | `terraform/infra/modules/eks/addons.tf`, always on                  | the kubelet of every node, every 15 s         | nothing: it only answers        |
| nodes | **Karpenter**                     | `terraform/platform/modules/karpenter/` (guide 07)                  | Pending pods, empty or underused nodes        | EC2 instances (starts, removes) |
| -     | **NodePool `limits`**             | `charts/karpenter-nodes`, `node_pool.cpu_limit` / `memory_limit_gi` | the sum of all Karpenter nodes                | nothing: a ceiling              |
| -     | **PodDisruptionBudget**           | the app's manifests: `k8s/examples/scaling/pdb.yaml`                | voluntary disruptions (drain, consolidation)  | nothing: it makes them wait     |

## The picture

```mermaid
flowchart LR
    L["more requests"] --> C["pods' CPU rises<br/>(metrics-server measures it)"]
    C --> H["HPA: average > 70 % of the request<br/>→ replicas 2 → 4"]
    H --> S{"room on a node?"}
    S -- yes --> R["new pods Running"]
    S -- no --> P["new pods Pending"] --> K["Karpenter starts a spot node<br/>(within the NodePool limits)"] --> R
    Q["less load"] --> H2["HPA: after 5 min, one pod at a time<br/>→ replicas 4 → 2"] --> E["a node empties"] --> K2["Karpenter removes it<br/>(consolidation)"]
```

## The code

### The example

`k8s/examples/scaling/` is a working example that nothing applies: copy it into your app's folder and change the
names, the image and the numbers. CI renders it and checks it against the Kubernetes schemas
(`terraform-pr.yml`, job `helm-charts`), so it cannot go out of date unseen. It is not under `k8s/apps/` on purpose:
Argo CD deploys every folder there.

| File                 | What                                                                    |
| -------------------- | ----------------------------------------------------------------------- |
| `kustomization.yaml` | the three files and a common label                                      |
| `deployment.yaml`    | a Deployment made for an HPA: no `replicas`, requests, a spread by node |
| `hpa.yaml`           | 2 to 6 pods at 70 % CPU, fast up, slow down                             |
| `pdb.yaml`           | at least one pod during a drain or a consolidation                      |

### The Deployment: three rules

```yaml
spec:
  # 1. NO replicas: the HPA owns the count
  template:
    spec:
      topologySpreadConstraints:
        - maxSkew: 1 # 3. a spread by node as a rule
          minDomains: 2 # ... even when there is only one node yet
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: DoNotSchedule
          labelSelector:
            matchLabels:
              app.kubernetes.io/name: example
          matchLabelKeys:
            - pod-template-hash
      containers:
        - name: app
          resources:
            requests: # 2. requests: the HPA's percent is a percent of these
              cpu: 250m
              memory: 256Mi
            limits:
              memory: 512Mi
```

1. **No `replicas`.** The HPA writes the count into the Deployment. A `replicas` in the manifest would be written
   back at every `kubectl apply` or Argo CD sync: the two fight, and the count jumps with every deploy.
2. **Requests.** `averageUtilization: 70` means 70 % of the **request**: with 250m requested, a new pod comes when
   the pods use more than ~175m on average. Without a request the HPA has nothing to divide by, and shows
   `<unknown>`. Karpenter sizes new nodes from the requests too.
3. **A spread by node.** The HPA's new pods should not all land on one node: one spot interruption would take them
   together. `DoNotSchedule` makes it a rule; if no node has room, the pod waits and Karpenter starts one.
   `matchLabelKeys: [pod-template-hash]` counts only the pods of the same version, so the old ones do not block a
   rollout. `maxSkew: 1` means **even**, not one pod per node: 6 pods on 2 nodes are 3 + 3.
   **`minDomains: 2`:** the scheduler only counts the nodes that exist. With a single apps node, that node is also
   the emptiest one, the skew stays 0, and every pod stacks on it: nothing waits, so Karpenter has no reason to start
   a node. With `minDomains: 2` and fewer than 2 nodes the emptiest counts as 0: the second pod waits, and Karpenter
   starts a second node. (Found while correcting the example after the second project; not yet seen in a live test.)

No CPU **limit**, only a memory limit: a CPU limit throttles the container, and a throttled pod looks less busy than
it is, so the HPA reacts later. Memory has no such effect, and its limit stops a leak before it takes the node.

### The HPA

```yaml
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
spec:
  scaleTargetRef: { apiVersion: apps/v1, kind: Deployment, name: example }
  minReplicas: 2
  maxReplicas: 6
  metrics:
    - type: Resource
      resource:
        name: cpu
        target: { type: Utilization, averageUtilization: 70 }
  behavior:
    scaleUp:
      stabilizationWindowSeconds: 0
      policies: [{ type: Percent, value: 100, periodSeconds: 30 }]
    scaleDown:
      stabilizationWindowSeconds: 300
      policies: [{ type: Pods, value: 1, periodSeconds: 60 }]
```

- **`minReplicas: 2`:** one pod is no availability (a rollout, a drain, a spot interruption). The PDB keeps one of
  the two.
- **`maxReplicas`:** the app's ceiling. The NodePool's `limits` is the ceiling for all nodes together: an app that
  asks for more pods than fit stays partly Pending instead of costing without end.
- **The formula:** `desired = ceil(current × current utilization / target)`. Four pods at 105 % with a 70 % target:
  ceil(4 × 105 / 70) = 6.
- **`behavior`:** up fast (at most doubling every 30 s), down slowly (the highest recommendation of the last
  5 minutes, then one pod a minute). Without the slow way down a load that comes and goes makes the count flap, and
  with it Karpenter's nodes.

### What the platform already gives

- **metrics-server** is always on (an EKS addon, guide 08): without it the HPA silently never scales.
- **Karpenter's NodePool** (guide 07) consolidates empty or underused nodes, so the nodes go away when the HPA scales
  down. `consolidateAfter: 1m` is when a node may first be looked at, not when it goes: in the third project's live
  test the first node went about 10 minutes after the HPA's scale-down, then the next (its default disruption budget
  takes one node at a time), and it chose the nodes cheapest to empty (one API pod each), not the oldest.
- **Pods per node:** the VPC CNI gives a medium 17 pods, and the DaemonSets take about 6 of them. A project with many
  small pods excludes the size (`karpenter_node_pool.excluded_instance_sizes`, e.g. `["nano", "micro", "small",
"medium"]`): in the third project a platform node already held 14 pods.
- **The `limits`** of the NodePool (`node_pool.cpu_limit` and `node_pool.memory_limit_gi` in the platform's tfvars)
  are the cost ceiling of the whole thing.

## Without Karpenter: `enable_karpenter = false`

The platform then has only the **system managed node group**: on-demand `t3.medium` nodes, a fixed number
(`desired_size` in the infra tfvars). What that means:

- **No node scaling.** Nothing changes `desired_size`; `max_size` is only a limit nobody uses. More pods than fit stay
  Pending for ever.
- **The apps share the system nodes** with the platform's own pods (CoreDNS, the LB controller, Envoy Gateway...).
  A t3.medium takes at most 17 pods, and the platform uses a good part of that.
- **`nodeSelector: node-role: apps` must go** from the manifests: no node has that label without Karpenter, and the
  pods would wait for ever. The system nodes are labelled `node-role: system`.
- **Observability cannot be on:** `enable_observability` requires Karpenter (a validation in the platform's
  variables): its ~10 pods do not fit on the system nodes.
- **The HPA still works**, within the room the fixed nodes have.

Good for a small, steady project where the cost must be predictable and the load does not change. For anything else,
one of the following.

## The alternatives to Karpenter

| Option                        | How it works                                                                                           | Good                                                                  | Not so good                                                                                                                                | When                                                               |
| ----------------------------- | ------------------------------------------------------------------------------------------------------ | --------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------ |
| **Fixed managed node group**  | `desired_size` changed by hand (tfvars, apply)                                                         | simplest; the cost is known in advance                                | no reaction to load; you are the autoscaler                                                                                                | steady load, a demo, a strict budget                               |
| **Cluster Autoscaler**        | a pod that watches Pending pods and changes the `desired_size` of the node groups' Auto Scaling groups | the classic, in every cloud; works with managed node groups           | only the instance types fixed in the node groups; slower (an ASG starts the instance); spot only through mixed groups; one group per shape | when the node shapes are known and few, or a team already knows it |
| **Karpenter** (this platform) | a pod that starts EC2 instances directly, choosing the type for the Pending pods                       | any type that fits, spot first, fast; consolidation repacks and saves | more permissions (it starts EC2 and passes a role, guide 07); the nodes are outside Terraform                                              | changing loads, cost-sensitive work, many pod shapes               |
| **EKS Auto Mode**             | AWS runs Karpenter-like node management for you (and the LB controller, the EBS driver, the CNI)       | almost nothing to install or upgrade; AWS patches the nodes           | a fee on top of every instance; less to configure, less to learn; much of this platform (guides 06-08) would be AWS's instead              | a production team that wants to run apps, not the platform         |
| **Fargate**                   | every pod gets its own small VM, no nodes at all                                                       | no nodes to manage or pay for when idle                               | no DaemonSets (Alloy, node-exporter), no EBS volumes, slower start, a higher price per CPU                                                 | a few small, stateless pods; batch jobs                            |

### What each would need in this repository

- **A fixed node group:** nothing new: `enable_karpenter = false`, a bigger `desired_size` and `instance_types` in the
  infra tfvars, and the `nodeSelector` out of the apps' manifests.
- **Cluster Autoscaler:** a new module in `terraform/platform/modules/` like the LB controller's: a
  `pod-identity-role` with the Auto Scaling permissions, and the Helm chart with `autoDiscovery.clusterName`. EKS tags
  a managed node group's Auto Scaling group for the autoscaler's discovery by itself. One Terraform change too:
  `lifecycle { ignore_changes = [scaling_config[0].desired_size] }` on the node group, otherwise every apply sets the
  count back to the tfvars' number. The autoscaler's minor version must match the cluster's.
- **EKS Auto Mode:** a different cluster (`compute_config`, `storage_config` and the load balancing setting on
  `aws_eks_cluster`), and the platform root would lose most of its modules. A new template, not a toggle.
- **Fargate:** a Fargate profile per namespace in the infra root, and a pod execution role.

None of them is built as a switch on purpose: code that never runs is never tested, and an untested switch is worse
than a page of text. When a project needs one, this page is the plan.

## Permissions in this part

| Who                         | Needs                                                                             | Has it from                              |
| --------------------------- | --------------------------------------------------------------------------------- | ---------------------------------------- |
| the HPA controller          | read pod metrics, write `deployments/scale`                                       | Kubernetes itself (control plane)        |
| metrics-server              | read the kubelets' `/metrics/resource`                                            | the EKS addon's own RBAC                 |
| Karpenter                   | start and stop EC2, pass the node role                                            | its Pod Identity role (guide 07)         |
| your deploy (CI, CodeBuild) | create and update `horizontalpodautoscalers` in the app's namespace (autoscaling) | the project's Role, if it deploys an HPA |

A project whose deploy runs `kubectl apply --prune` lists the HPA in its prune allowlist too
(`--prune-allowlist=autoscaling/v2/HorizontalPodAutoscaler`), otherwise a removed HPA stays in the cluster.

## Check it

```bash
kubectl top pods -n <app>                         # metrics-server answers: the HPA can measure
kubectl get hpa -n <app>                          # TARGETS like 12%/70%; <unknown> = no requests or no metrics
kubectl describe hpa <name> -n <app>              # the events: every decision with its reason

# A quick load from inside the cluster (in a second terminal), then watch the HPA, the pods and the nodes:
kubectl run load -n <app> --rm -it --image=busybox:1.37 --restart=Never -- \
  /bin/sh -c 'while true; do wget -q -O- http://<service>:<port>/ > /dev/null; done'
kubectl get hpa,pods -n <app> -w
kubectl get nodeclaims -w                         # Karpenter: a new node when the pods do not fit
```

Stop the load (Ctrl+C): after the scale-down window (5 minutes in the example) the HPA removes one pod a minute, and
Karpenter removes the emptied nodes some minutes later.

### Trying it under load

A real load test, with numbers at the end: [k8s/examples/loadtest](../../../k8s/examples/loadtest) is a k6 Job (the
targets, the users and the time in a ConfigMap; a token for an API behind a sign-in exchanged in `setup()`, right
before the load). The third project's run, 60 users for 4 minutes against its API's Service: 434,819 requests, 0
failed, the HPA 2 → 6, Karpenter 2 → 4 apps nodes in about a minute, and back. Two things to know:

- **The token:** a refresh token for a load test comes from its own sign-in (a private browser window, closed at
  once). With refresh token rotation every refresh token works once, and an app open in a browser renews first: the
  load test then gets `invalid_grant`.
- **Karpenter's log** may say "pod(s) have a preferred TopologySpreadConstraint which can prevent consolidation": a
  `ScheduleAnyway` spread counts as a rule in its simulation. It slowed nothing there; with many such pods, prefer the
  spread by node as the only rule.

## When it fails

| What you see                                         | Why                                                                               | Fix                                                                                               |
| ---------------------------------------------------- | --------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------- |
| `TARGETS <unknown>/70%`                              | a container without a CPU request, or metrics-server not answering                | requests on **every** container (sidecars too); `kubectl top pods`                                |
| the count jumps back to 2 at every deploy            | `replicas` in the manifest                                                        | remove it (and see the trap below)                                                                |
| new pods `Pending`, no new node                      | the NodePool's `limits` reached, or the `nodeSelector` matches no NodePool        | `kubectl get nodepool default -o yaml` (status.resources vs spec.limits); `kubectl describe pod`  |
| the count goes up and down every few minutes         | no `behavior`, a too short scale-down window                                      | `scaleDown.stabilizationWindowSeconds: 300`, one pod a minute                                     |
| it never scales above 1 pod per node                 | a required pod anti-affinity by hostname, more pods than nodes                    | a topology spread (`maxSkew: 1`) instead: it allows 2 and 1, an anti-affinity only 1              |
| nodes stay after the scale-down for 10-20 minutes    | consolidation checks and simulates first, and takes one node at a time            | wait; `kubectl get events -A \| grep -i -E 'consolidat\|disrupt'` says what it decided and why    |
| pods stopping show `Error`                           | exit code 143 (SIGTERM): a clean stop, Kubernetes calls any non-zero exit `Error` | nothing; only 137 (SIGKILL after the grace period) needs a longer `terminationGracePeriodSeconds` |
| scales on CPU, but the app is slow on something else | the bottleneck is not CPU (the database, a queue, memory)                         | a different metric: memory, or custom metrics (KEDA, Prometheus Adapter): a later add-on          |

### The trap: removing `replicas` from a Deployment that had it

`kubectl apply` remembers what it applied last (an annotation). If the last apply had `replicas: 2` and the new
manifest has none, apply treats the field as **deleted**, and Kubernetes sets the default: **1 pod**, for a moment,
before the HPA corrects it. On a live app, remove the field from that memory first, then apply:

```bash
kubectl apply edit-last-applied deployment/<name> -n <app>   # delete the replicas line, save
kubectl apply -k k8s/apps/<app>/                             # now without replicas: nothing changes
```

Argo CD needs no such step, but the `replicas` must still go from git, or it reverts the HPA at every sync.

## More

- Kubernetes: "Horizontal Pod Autoscaling" and its walkthrough, "HorizontalPodAutoscaler Walkthrough".
- Kubernetes: "Migrating Deployments and StatefulSets to horizontal autoscaling" (the trap above).
- Karpenter: "NodePools" (limits, disruption) and "Disruption" (consolidation, interruption).
- EKS best practices: "Cluster Autoscaling" (Karpenter and Cluster Autoscaler side by side).
- This repository: guide 07 (Karpenter), guide 08 (metrics-server), guide 10 (why `replicas` stays out of git with
  Argo CD).
- **In the projects** (what the four applications did with it, what their live tests found):
  [scaling and spot machines](../the-projects-as-examples.md#scaling-and-spot-machines-guides-07-13).
