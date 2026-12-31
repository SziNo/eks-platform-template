# Learning path: how to understand this platform

This repository is meant to be learned from, not only used. This page tells you **what to read, in which order, and
how**, so that at the end you can explain every part of it: what it does, why it is built this way, and what breaks
without it.

## The documents

| Document                                                                   | Answers                                                                             | Language  |
| -------------------------------------------------------------------------- | ----------------------------------------------------------------------------------- | --------- |
| [README.md](../README.md)                                                  | **what** the platform is and **how to run it**, step by step                        | English   |
| [guides/](guides/README.md)                                                | **how** the pieces fit together: our own code, explained, and how to check it       | English   |
| [eks-jogosultsagok.md](eks-jogosultsagok.md) ("md" in comments)            | the **theory** of AWS and Kubernetes permissions, and why EKS works the way it does | Hungarian |
| [notes.md](notes.md)                                                       | **why** it was decided so, with the alternatives, and what the live tests found     | English   |
| [guides/questions/check-questions.md](guides/questions/check-questions.md) | **do you understand it?** Questions per topic, the answers folded                   | English   |
| [guides/00-foundations.md](guides/00-foundations.md)                       | **the basic words**, for someone new to the cloud, Kubernetes and Terraform         | English   |
| [guides/glossary.md](guides/glossary.md)                                   | **what does this word mean?** One line each, with where it is explained             | English   |
| [guides/the-projects-as-examples.md](guides/the-projects-as-examples.md)   | **how was it used for real?** The four projects, topic by topic, and their failures | English   |
| [k8s/apps/README.md](../k8s/apps/README.md)                                | the rules for a project's application folders (GitOps)                              | English   |

The code itself is the fifth document: every file starts with a comment that says what it is for, and the comments
point to `md X.Y` where the theory is.

## How to study one topic: the cycle

Every topic below is learned in the same five steps. Do not skip the last two: they turn reading into knowing.

1. **Guide:** read the topic's guide with the code open beside it (the guide quotes excerpts; read the whole file).
2. **Theory (md):** read the listed chapters of `eks-jogosultsagok.md`. The guide says **what** we did, the md
   **why it works** that way.
3. **Decisions (notes):** read the listed sections of `notes.md`. For every decision, ask yourself why the
   alternative in the right-hand column was rejected.
4. **Questions:** answer the topic's questions **out loud or on paper**, then open the answer. A wrong answer is the
   most useful one: go back to the guide.
5. **Check it:** on a running environment, run the guide's "Check it" commands and compare the output with the
   expected one. Without an environment, read the expected output and predict what a wrong setting would print.

Good habits on the way:

- **Draw it.** Every guide has a diagram; redraw it from memory after reading. If you cannot, read it again.
- **Ask "who is calling whom, with which identity?"** at every arrow (md 2: the four questions). Most of EKS is
  this question.
- **Break it on purpose** (in your own test environment): remove a permission, rename a tag, and read the error.
  The guides' "When it fails" tables tell you what to expect.
- **Explain it to someone** (or to a rubber duck). If you cannot explain it simply, you do not understand it yet.

## Before you start: if all of this is new

If "VPC", "pod", "Terraform state" or "pull request" mean nothing yet, start here, not with the theory below:

1. [guides/00-foundations.md](guides/00-foundations.md): every basic idea in plain words, each with an example from
   this platform and the projects (about an hour).
2. The check questions' topic 17, ["The basics"](guides/questions/check-questions.md#17-the-basics): answer them
   before you go on.
3. Keep the [glossary](guides/glossary.md) open while you read the rest.
4. Whenever a guide feels abstract, look the topic up in
   [the projects as examples](guides/the-projects-as-examples.md): where a real application used it, and what went
   wrong.

You do not need to know everything on that page by heart: it is enough to recognize the words, so the guides can
teach the details.

## Stage 0: the foundations

Before the platform itself, the concepts everything else is built on: the permissions of AWS and Kubernetes. If they
are familiar, skim them.

| Read                                                 | What you get                                                         |
| ---------------------------------------------------- | -------------------------------------------------------------------- |
| md 1, 2, 3                                           | the big picture of permissions, the four questions, the basic words  |
| md 4 (4.1-4.4 first; 4.5-4.6 come back at Karpenter) | IAM: identities, the two policies of a role, how a request is judged |
| md 5                                                 | Kubernetes: ServiceAccounts and RBAC                                 |
| md 6                                                 | the bridges between the two worlds: who gets across, and how         |

**Check yourself:** without looking, list the four bridges of md 6 and one component of this platform for each.

## Stage 1: the big picture

| Read                                                                                                         | What you get                                                                                     |
| ------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------ |
| [README.md](../README.md): "What the platform includes", "Repository structure"                              | what is in the box                                                                               |
| [guides/infrastructure/00-big-picture.md](guides/infrastructure/00-big-picture.md)                           | the four Terraform roots, their order, their links                                               |
| notes: "Phase 0" ("A template repository", "Separate Terraform roots")                                       | why four roots and not one                                                                       |
| [guides/infrastructure/12-helm-kustomize-terraform.md](guides/infrastructure/12-helm-kustomize-terraform.md) | the tools that install everything on the cluster: Helm, Kustomize, and why Terraform drives Helm |

**Check yourself:** why can the `platform` root not be in the same Terraform root as `infra`? (Questions, topic 1.)

## Stage 2: the platform, topic by topic

In this order: each topic builds on the ones before it. Use the cycle above for every row.

| #   | Topic                     | Guide                                                                                       | md (theory)    | notes (decisions, findings)                                                                                          | Questions |
| --- | ------------------------- | ------------------------------------------------------------------------------------------- | -------------- | -------------------------------------------------------------------------------------------------------------------- | --------- |
| 1   | State and the backend     | [01](guides/infrastructure/01-bootstrap-state.md)                                           | –              | "The bootstrap root", "The S3 backend"                                                                               | 1, 2      |
| 2   | Network                   | [02](guides/infrastructure/02-network.md)                                                   | 13.1           | "Phase 1: Network"                                                                                                   | 3         |
| 3   | Cluster, nodes, access    | [03](guides/infrastructure/03-eks-cluster.md)                                               | 7, 8           | "Phase 2", "`node-role`", Live test 1 problem 4                                                                      | 4         |
| 4   | Addons and Pod Identity   | [04](guides/infrastructure/04-addons-pod-identity.md)                                       | 9              | "Phase 3", "`pod-identity-role`"                                                                                     | 5         |
| 5   | ECR and GitHub OIDC       | [05](guides/infrastructure/05-ecr-github-oidc.md)                                           | 10             | "Phase 4", Live test 1 problem 1                                                                                     | 6         |
| 6   | Load balancers            | [06](guides/infrastructure/06-lb-controller.md)                                             | 4.5, 13.5      | "AWS Load Balancer Controller", Live test 1 problem 3                                                                | 7         |
| 7   | Karpenter                 | [07](guides/infrastructure/07-karpenter.md)                                                 | 4.6, 8.3, 13.4 | "Karpenter: own code", Live test 2 problems 1-3                                                                      | 8         |
| 8   | Gateway, storage, metrics | [08](guides/infrastructure/08-gateway-storage-metrics.md)                                   | 13.5, 13.6     | "Gateway API", "Default gp3 StorageClass", "The order of the next phases, and metrics-server", Live test 1 problem 2 | 9         |
| 9   | Observability             | [09](guides/infrastructure/09-observability.md)                                             | 19             | "Phase 8", Live test 2 problem 2                                                                                     | 10        |
| 10  | GitOps                    | [10](guides/infrastructure/10-gitops-argocd.md), [k8s/apps](../k8s/apps/README.md)          | 20, 21         | "Phase 9", Live test 2 problems 4-5, "Testing GitOps from a branch"                                                  | 11        |
| 11  | Cost guardian and cost    | [11](guides/infrastructure/11-cost-guardian.md)                                             | 16, 18         | "Phase 7", "A shared AWS account", "The bill"                                                                        | 12        |
| 12  | Scaling                   | [13](guides/infrastructure/13-scaling.md), [k8s/examples/scaling](../k8s/examples/scaling/) | –              | "The first project" (two pods on one spot node)                                                                      | 15        |

Topic 12 builds on 7 (Karpenter) and 8 (metrics-server): the HPA scales the pods, Karpenter the nodes, and the
alternatives (Cluster Autoscaler, EKS Auto Mode, Fargate, a fixed node group) are compared there.

Two shared modules appear everywhere: `node-role` is explained in guide 03, `pod-identity-role` in guide 04. Learn
them well there; every later guide calls them.

**Check yourself after topic 7:** draw every identity of the platform (md 13.1 is the answer): who it is, what
trusts it, what it may do. This one drawing is the core of the whole repository.

## Stage 3: run it yourself

Reading is half of it. Build the environment once, from your own repo, following the README step by step:

1. `./scripts/cost-estimate.sh`: know what it costs before you start (with one NAT gateway: ~0.3 USD an hour).
2. `./scripts/apply-all.sh`: read every plan before you answer `y`. Count what is created, and find it in the guides.
3. `./scripts/smoke-test.sh`: then the guides' "Check it" commands, topic by topic.
4. Break something on purpose (one thing at a time), find it with the "When it fails" tables, fix it.
5. Optional, with an app deployed: the load test of guide 13 ("Trying it under load"). Watch the HPA add pods and
   Karpenter add a node, then both go back. The whole acceptance list: [scripts 03](guides/scripts/03-live-test.md).
6. `./scripts/teardown.sh`: read its output; every step is explained in the scripts guide.

The cost guardian (`./scripts/cost-guardian.sh apply`, README step 9) mails you if you forget the last step.

## Stage 4: the automation around it

| #   | Topic   | Guide                                                                                                            | md   | notes                                     | Questions |
| --- | ------- | ---------------------------------------------------------------------------------------------------------------- | ---- | ----------------------------------------- | --------- |
| 13  | CI/CD   | [ci-cd 01 → 04](guides/ci-cd/01-how-to-think.md) (how to think, the workflows, a worked example, push vs GitOps) | 10.2 | "Phase 6: CI/CD with GitHub Actions"      | 13        |
| 14  | Scripts | [scripts 01 → 02](guides/scripts/01-bash-and-common.md) (the bash, every script)                                 | –    | "Lifecycle scripts", "The teardown order" | 14        |

CI/CD comes after the platform on purpose: a pipeline is only clear when you know what it builds.

## Stage 5: the live tests, as case studies

The best material of the repository: real failures, found on a real account, with the way to the cause.

- notes: "Live test 1", "Live test 2"; md 17 and 21 (the same, seen through permissions).

- The projects' live tests: [the projects as examples](guides/the-projects-as-examples.md), "The live tests as case
  studies", and each project's `docs/project-notes.md`, "Phase H".

Read each problem like a puzzle: read the **symptom**, stop, and write down what you would check first and what you
think the cause is. Then read on. Compare your path with the one in the notes. These are also the stories to tell
in an interview: a problem, how it was narrowed down, the fix, and the lesson.

## Stage 6: deeper into permissions

When the platform is clear, the rest of the md widens it to real projects:

| md     | What you get                                                                     |
| ------ | -------------------------------------------------------------------------------- |
| 11, 12 | who gets what in real projects; when to extend a role and when to make a new one |
| 14     | troubleshooting: a symptom → cause → check table                                 |
| 15     | a checklist and a glossary: use it to test yourself on every word                |
| 16     | a shared AWS account: what is common, how to keep yours apart                    |

## Before an interview

- Answer all the questions of [check-questions.md](guides/questions/check-questions.md) out loud, without opening
  the answers. The **(build)** ones came up while the platform was built: they are the realistic ones.
- Prepare three short stories from the live tests (symptom → how you narrowed it down → fix → lesson).
- Be able to explain, in two minutes each: Pod Identity vs IRSA (md 9.4), access entries vs `aws-auth` (md 7.5),
  how Karpenter picks and replaces nodes (guide 07), why an HPA and Karpenter need each other and what you would use
  without Karpenter (guide 13), push vs GitOps (guide ci-cd 04), keyless CI with OIDC (md 10).
- Know the numbers: what an hour costs, what costs the most (the NAT gateways), how to make it cheaper.
