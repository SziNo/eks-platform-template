# Guides: how the platform works

> New here? Start with the learning path, [docs/README.md](../README.md): it says how these guides fit together with
> the notes, the permissions guide and the questions.

Three documents, three questions:

| Document                    | Answers                                                                                  | Language  |
| --------------------------- | ---------------------------------------------------------------------------------------- | --------- |
| `docs/notes.md`             | **what** was decided and **why**, with the alternatives, in the order it happened        | English   |
| `docs/eks-jogosultsagok.md` | the **theory** of EKS permissions (`md X.Y` in code comments points to it)               | Hungarian |
| `docs/guides/` (here)       | **how** the pieces of this repository fit together, with the code, and how to check them | English   |

## Reading order

```mermaid
flowchart LR
    F["00-foundations<br/>(if new)"] --> A
    A["infrastructure/<br/>00 → 13"] --> B["ci-cd/<br/>01 → 05"]
    A --> C["scripts/<br/>01 → 03"]
    B --> D["questions/<br/>check yourself"]
    C --> D
```

New to the cloud, Kubernetes or Terraform? Read [00-foundations.md](00-foundations.md) first, and keep the
[glossary](glossary.md) open. [The projects as examples](the-projects-as-examples.md) shows every topic in the four
real applications built on this platform.

Then start with `infrastructure/00-big-picture.md`: it shows how the four Terraform roots build on each other, and how to
read the other guides. The CI/CD and the scripts guides assume you know what they build.

## The guides

| Folder            | Guide                                                                           | Covers                                                                                                                 |
| ----------------- | ------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------- |
| (here)            | [00-foundations.md](00-foundations.md)                                          | the basic words, with examples: cloud, network, identity, containers, Kubernetes, Terraform, git, CI/CD, observability |
|                   | [glossary.md](glossary.md)                                                      | every word in one line, with where it is explained                                                                     |
|                   | [the-projects-as-examples.md](the-projects-as-examples.md)                      | the four projects topic by topic, and what their live tests found                                                      |
| `infrastructure/` | [00-big-picture.md](infrastructure/00-big-picture.md)                           | the four roots, the order, what depends on what                                                                        |
|                   | [01-bootstrap-state.md](infrastructure/01-bootstrap-state.md)                   | the state bucket, the S3 backend, locking, the local override                                                          |
|                   | [02-network.md](infrastructure/02-network.md)                                   | VPC, subnets, NAT gateways, the tags controllers look for                                                              |
|                   | [03-eks-cluster.md](infrastructure/03-eks-cluster.md)                           | the cluster, the system node group, the `node-role` module, access entries                                             |
|                   | [04-addons-pod-identity.md](infrastructure/04-addons-pod-identity.md)           | EKS addons, their order, the `pod-identity-role` module                                                                |
|                   | [05-ecr-github-oidc.md](infrastructure/05-ecr-github-oidc.md)                   | ECR repositories, the three CI roles, trust vs permission                                                              |
|                   | [06-lb-controller.md](infrastructure/06-lb-controller.md)                       | the official policy, tag conditions, how a load balancer is born                                                       |
|                   | [07-karpenter.md](infrastructure/07-karpenter.md)                               | node role, interruption queue, six policies, EC2NodeClass and NodePool                                                 |
|                   | [08-gateway-storage-metrics.md](infrastructure/08-gateway-storage-metrics.md)   | Envoy Gateway, the gp3 StorageClass, metrics-server                                                                    |
|                   | [09-observability.md](infrastructure/09-observability.md)                       | Prometheus, Grafana, Loki, Alloy                                                                                       |
|                   | [10-gitops-argocd.md](infrastructure/10-gitops-argocd.md)                       | Argo CD, the AppProject, the ApplicationSet                                                                            |
|                   | [11-cost-guardian.md](infrastructure/11-cost-guardian.md)                       | budget, anomaly detection, the leftover check, the AI summary                                                          |
|                   | [12-helm-kustomize-terraform.md](infrastructure/12-helm-kustomize-terraform.md) | Helm, Kustomize, and why Terraform installs the charts                                                                 |
|                   | [13-scaling.md](infrastructure/13-scaling.md)                                   | the HPA and Karpenter together; the alternatives without Karpenter                                                     |
| `ci-cd/`          | [01-how-to-think.md](ci-cd/01-how-to-think.md)                                  | how to design CI/CD for infrastructure and for an application                                                          |
|                   | [02-the-workflows.md](ci-cd/02-the-workflows.md)                                | the workflows of this repo and how they work together                                                                  |
|                   | [03-worked-example.md](ci-cd/03-worked-example.md)                              | from zero: an ECR module and its GitHub Actions workflow                                                               |
|                   | [04-push-vs-gitops.md](ci-cd/04-push-vs-gitops.md)                              | deploying an app: GitHub Actions (push) or Argo CD (pull), with examples                                               |
|                   | [05-the-deploy-bot.md](ci-cd/05-the-deploy-bot.md)                              | a GitHub App writes the new image tag into git for GitOps; the projects' cases                                         |
| `scripts/`        | [01-bash-and-common.md](scripts/01-bash-and-common.md)                          | the bash used in the scripts, every helper of `lib/common.sh`                                                          |
|                   | [02-the-scripts.md](scripts/02-the-scripts.md)                                  | each script: what it does, in which order, and why                                                                     |
|                   | [03-live-test.md](scripts/03-live-test.md)                                      | the live test: the platform's acceptance checklist, with the third project's results                                   |
| `questions/`      | [check-questions.md](questions/check-questions.md)                              | questions per topic, the answers folded                                                                                |

## How every infrastructure guide is built

1. **The problem:** what it solves.
2. **The pieces:** a table of every part and where it lives.
3. **The picture:** a diagram.
4. **The code:** excerpts from our own files, with their paths, each followed by an explanation.
5. **Permissions in this part:** who is who, what each identity may do, which bridge of md 6 it is.
6. **Check it:** commands and the output to expect.
7. **When it fails:** common errors and what they mean.
8. **More:** the matching part of `docs/notes.md` and the chapters of `docs/eks-jogosultsagok.md`.

The shared modules (`terraform/modules/node-role`, `terraform/modules/pod-identity-role`) are explained in detail
once (guides 03 and 04); the other guides show how they call them and link back.
