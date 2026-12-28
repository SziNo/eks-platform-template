# Scripts 03. The live test: the platform's acceptance checklist

Every project on this template ends with a live test: the whole thing built on AWS, checked point by point, and torn
down the same day. This is the platform's part of that list, the one the third project (timeledger-cloud-native) ran
on 2026-12-27, with what each point showed there. A project adds its own points (its sign-in, its data, its headers).

## Before

```bash
aws sts get-caller-identity && gh auth status
./scripts/leftovers.sh                 # nothing left from an earlier run
./scripts/cost-estimate.sh --app-nodes 1
./scripts/cost-guardian.sh apply       # then confirm the subscription mail
```

Note the start time: the next day's bill is read against it.

## The points

| #   | What                                    | How                                                                                                                                                 | Seen in the third project                                                         |
| --- | --------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------- |
| 1   | the build                               | `time ./scripts/apply-all.sh`                                                                                                                       | infra 14 minutes; every root applied                                              |
| 2   | Argo CD's first sync                    | `kubectl -n argocd get applications`; an ExternalSecret `SecretSyncedError` at first is expected (`apply-all.sh` force-syncs them)                  | passed at the 9th retry, before the retry had no count limit                      |
| 3   | `restricted` on project namespaces      | `kubectl get ns <app> --show-labels`; every pod admitted                                                                                            | held                                                                              |
| 4   | two pods on two nodes (`minDomains: 2`) | `kubectl -n <app> get pods -o wide`                                                                                                                 | Karpenter started the second node for the second pod                              |
| 5   | the HPA and Karpenter under load        | [k8s/examples/loadtest](../../../k8s/examples/loadtest); watch `get hpa -w` and `get nodes -L karpenter.sh/nodepool,topology.kubernetes.io/zone -w` | 2 → 6 pods, 2 → 4 apps nodes in about a minute, 3 pods per zone                   |
| 6   | the way back: scale-down, consolidation | delete the load; watch the pods, the nodes, `kubectl get events -A \| grep -i -E 'consolidat\|disrupt'`                                             | 2 pods 10 minutes after the load; nodes one at a time about 10 minutes later      |
| 7   | the PDB during a drain                  | `kubectl -n <app> get pods -w` while Karpenter empties a node                                                                                       | the new pod ready in 5-6 s, before the old one stopped                            |
| 8   | an alert really fires                   | cause its problem (e.g. bad tokens for a 401 rule), then Grafana → Alerting → Alert rules                                                           | the rule could not fire until its metric filter was fixed                         |
| 9   | the app's dashboard (sidecar)           | `./scripts/ui.sh grafana` → Dashboards                                                                                                              | appeared, with the load test as a wave                                            |
| 10  | the AppProject's denied namespaces      | `kubectl -n argocd get appproject project -o yaml`                                                                                                  | the platform's namespaces and `extra_denied_namespaces` denied                    |
| 11  | a deploy through git                    | a change merged; the image, the bot's pull request, Argo CD's sync (it polls every 3 minutes)                                                       | about 9 minutes from the merge to the new version                                 |
| 12  | a rollback through git                  | `git revert` of the bot's commit, in a pull request                                                                                                 | 3 min 22 s, no image build                                                        |
| 13  | a clean stop                            | the exit code of a stopping pod: `-o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}'`                                           | 143 (SIGTERM), shown as `Error`: fine; 137 would not be                           |
| 14  | the cost guardian                       | `./scripts/cost-guardian.sh test`: two mails                                                                                                        | both arrived; the summary's advice led to the prompt change                       |
| 15  | an internal Gateway, if used            | `aws elbv2 describe-load-balancers` → `scheme: internal`; the app only through CloudFront's VPC origin                                              | held                                                                              |
| 16  | the teardown                            | `./scripts/teardown.sh`, then `./scripts/cost-guardian.sh destroy`, then `./scripts/leftovers.sh`                                                   | 21 minutes; every section "none"                                                  |
| 17  | the bill                                | Cost Explorer the next day, by service and usage type, against the estimate (the day before as the baseline)                                        | 1.33 USD: 0.40 an hour for 2.2 hours (estimate 0.41) + 0.44 of images via the NAT |

## Why each point is there

- **1-4** are the first sync of a fresh lab: the things that only fail once, on an empty account.
- **5-7** are what a platform is for: capacity that follows the load and goes away after it, without dropping
  requests. Only a real load shows it; a pod that cannot fit (the smoke test) proves the first half only.
- **8** because a rule that never fired has never been tested: valid PromQL can still watch nothing.
- **11-13** are GitOps' promise: git is the only way in, both ways.
- **16** because a learning account must cost nothing the next day, and the tagging API forgets late.
