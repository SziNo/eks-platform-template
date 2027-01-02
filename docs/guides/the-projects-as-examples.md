# The projects as examples: one platform, four real applications

The guides explain the platform with its own code. This page shows **what real applications did with it**: four
projects, each built on this template, each built on AWS and tested live, from an empty account back to an empty
account. When a guide's idea feels abstract, look here for where it was used, and how it went.

New to the words? [00-foundations.md](00-foundations.md) first. Every project repository has the same layout (below),
so once you can read one, you can read all of them.

## The four projects

| Project                                                                                   | What it is                                                                    | Stack                               | Deploy                      | Tested live |
| ----------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------- | ----------------------------------- | --------------------------- | ----------- |
| [helpdesk-cloud-native](https://github.com/SziNo/helpdesk-cloud-native)                   | support tickets: customers open them, staff answer                            | React, Django, PostgreSQL           | push (CodeBuild in the VPC) | 2026-12-20  |
| [feedback-insights-cloud-native](https://github.com/SziNo/feedback-insights-cloud-native) | customer feedback tagged by an AI model, shown as trends                      | React, FastAPI, MySQL, Bedrock, SQS | GitOps (Argo CD)            | 2026-12-23  |
| [timeledger-cloud-native](https://github.com/SziNo/timeledger-cloud-native)               | a multi-tenant timesheet: companies kept apart in one database                | Angular, Spring Boot, PostgreSQL    | GitOps                      | 2026-12-27  |
| [dishpatch-cloud-native](https://github.com/SziNo/dishpatch-cloud-native)                 | food delivery: several services, queues, a cache; broken on purpose for AIOps | Vue, .NET, PostgreSQL, SQS, Valkey  | GitOps                      | 2026-12-31  |

Dishpatch is built on the AIOps template, which is itself built on this one; the other three directly on this one.

**Which one to read for what:**

| You want to learn                                                    | Read                                                                       |
| -------------------------------------------------------------------- | -------------------------------------------------------------------------- |
| the simplest complete app on the platform, and a push deploy         | Helpdesk                                                                   |
| GitOps from zero, the deploy bot, calling an AI model with no key    | Feedback                                                                   |
| sign-in (Cognito), tenants kept apart, scaling under load, rollbacks | Timeledger                                                                 |
| many services, queues, a cache, traces, incidents and their analysis | Dishpatch                                                                  |
| how a live test finds what reading cannot                            | every project's `docs/project-notes.md`, its "Phase H" (Dishpatch: G to I) |

## How a project repository is laid out

| Folder / file               | What is in it                                                                                                                      |
| --------------------------- | ---------------------------------------------------------------------------------------------------------------------------------- |
| `apps/`                     | the application's code, its Dockerfiles, its tests; runs locally with `docker compose up`                                          |
| `terraform/app/`            | **one more Terraform root**: the project's own AWS parts (database, CloudFront, queues, secrets...)                                |
| `k8s/apps/<project>/`       | the Kubernetes objects of the app (Deployments, Services, routes, alert rules, dashboards)                                         |
| `k8s/jobs/`                 | one-off Jobs started by scripts (a load test, an import, the first admin)                                                          |
| `scripts/<project>-*.sh`    | the project's own steps: prepare the users, deploy the frontend, run a load test                                                   |
| `docs/project-notes.md`     | every decision with its reasons and alternatives, and what the live test found                                                     |
| `docs/project-questions.md` | check questions about the project                                                                                                  |
| everything else             | the template's files, changed as little as possible, so a later fix can be taken over ([how](#taking-the-templates-later-changes)) |

## Taking the template's later changes

The template keeps improving after a project was made from it. How its changes reach the project depends on **how the
project's repository was made**:

|                                      | "Use this template" (GitHub's button, `gh repo create --template`) | A clone with the whole history                                          |
| ------------------------------------ | ------------------------------------------------------------------ | ----------------------------------------------------------------------- |
| The first commit                     | all the template's files in one new commit                         | the template's own history goes on                                      |
| A commit in common with the template | **none**                                                           | yes                                                                     |
| Taking the changes                   | a patch (below); `git merge` refuses: "unrelated histories"        | `git merge upstream/main` in a pull request                             |
| The pull request                     | an ordinary squash merge                                           | a merge commit, never a squash, or git forgets what it already took     |
| Who                                  | Helpdesk, Feedback, Timeledger                                     | the AIOps template (from this one), Dishpatch (from the AIOps template) |

Both need the template as a second remote, once:

```bash
git remote add upstream https://github.com/SziNo/eks-platform-template.git
git remote set-url --push upstream DISABLED     # never push to the template by mistake
```

**The patch.** Git cannot know where the project left the template, so the project writes it down in its notes: the
template's commit it has now. The change since then is a plain difference:

```bash
git fetch upstream && git switch -c template-update
git diff <the template's commit in your notes> upstream/main -- . ':!docs' ':!README.md' | git apply -3
git rev-parse --short upstream/main             # the new commit: write it into the notes
```

`-3` turns a place both sides changed into an ordinary conflict with markers, instead of refusing the whole patch.
`docs/` and `README.md` are left out because a project has its own. The first time, when nothing is written down yet:
the project's first commit is identical to one of the template's (`git diff <first commit> <template commit>` is
empty); that one is the start.

**Read the scripts afterwards, even without a conflict.** In Helpdesk both sides had taught `teardown.sh` to destroy
the app's AWS parts, in two different places. Git saw no conflict and kept both (its notes, "Brought up to the
template").

**An updated project is not a tested one.** Each of the three names two versions in its README: the commit that was
tested live, and `main`, updated but not tested live yet.

## Topic by topic

### The way in (guides 02, 06, 08)

All four put **CloudFront** in front: the page comes from a private S3 bucket, and `/api/*` goes through a **VPC
origin** to an **internal** load balancer and Envoy Gateway. The API has no public address. Page and API share one
domain, so the browser needs no CORS and the Content-Security-Policy can say `'self'`.

- **Helpdesk** was the first with an internal Gateway and checked it with its own commands; Dishpatch's live session
  found that the template's smoke test still tried to call it from your machine, where an internal address cannot be
  reached. The smoke test now calls it from a pod inside the cluster (the template's notes).
- **Feedback** added a strict CSP on every answer, and checked that the API sees the user's real address through
  CloudFront, the load balancer and Envoy, not one of theirs (its notes, H6), so its per-address login limit counts real
  users.

### Who may do what in AWS (guides 04, 05)

No project stores an AWS key anywhere:

- The **CI** proves itself to AWS with **GitHub OIDC** and gets a role for minutes (guide 05).
- The **pods** get roles through **Pod Identity**. Feedback's worker may call one Bedrock model; Dishpatch has one role
  per service, each allowed only its own queues; External Secrets may only read the project's secrets.
- Feedback tested the refusal on purpose (H10): an explicit deny on the worker's role, and the worker's errors and the
  alert showed exactly what a missing right looks like.

### Images and registries (guide 05)

- **Helpdesk:** ECR, in the same account; the CI's `ecr-push` role.
- **Feedback, Timeledger, Dishpatch:** GHCR (GitHub's registry): no ECR repository to create, pay for or give push
  rights to. The CI pushes with the workflow's own GitHub token.

### Deploying (ci-cd 04, 05; guide 10)

- **Helpdesk, push:** GitHub Actions starts an AWS CodeBuild build **inside the VPC**, which applies the manifests. The
  cluster's API stays closed to the internet, and the build may touch one namespace only.
- **Feedback, Timeledger, Dishpatch, GitOps:** the CI builds the image, the **deploy bot** opens a pull request that
  changes the tag in `k8s/`, the checks pass, it merges itself, Argo CD rolls it out. Nobody outside the cluster has a
  right on it. Timeledger's live test rolled a deploy back with `git revert`.
- **Feedback** found that Argo CD's first sync gave up after a few retries, minutes before the database and its secret
  existed, and never tried again; the template's ApplicationSet now retries for much longer (its notes, H2).

### The order of a deploy: migrations and sync waves (guide 10)

An app cannot start before its database tables exist, and the migration cannot run before its password is there.
With a push deploy the script keeps the order (Helpdesk: the migration Job, then the rollout). With Argo CD, every
object gets a **sync wave** (`argocd.argoproj.io/sync-wave`): lower waves first, and Argo CD waits until a wave is
healthy. A **hook** is a Job Argo CD runs at that step. Dishpatch's order (`k8s/apps/dishpatch/kustomization.yaml`):

| Wave | What                                                                           |
| ---- | ------------------------------------------------------------------------------ |
| -4   | the ServiceAccounts, the ExternalSecrets (one Secret per process), ConfigMaps  |
| -3   | a hook: the database roles and schemas, as the master user                     |
| -2   | a hook: the migrations, as the owner role                                      |
| -1   | a hook: the demo data                                                          |
| 0    | the services, their route, the PodDisruptionBudgets, the alerts, the dashboard |

**Helpdesk** learned the push version of the same lesson: its first deploy into an **empty** namespace failed,
because the migration Job used a ServiceAccount that only the later step created. A deploy must work into an empty
namespace, not only into one where it ran before (its notes, "Fix 1").

### Databases and secrets

- **RDS** in the private subnets, TLS required: PostgreSQL for Helpdesk, Timeledger and Dishpatch, MySQL for Feedback.
- The passwords live in **Secrets Manager**; the **External Secrets** operator copies them into Kubernetes Secrets.
  Nothing secret is in git or in an image.
- **Timeledger** keeps tenants apart **in the database**: row-level security on every table, the tenant taken from
  the sign-in token, one database role per process.

### Queues and dead letters

A **queue** (SQS) lets one service hand work to another without waiting for it. A message that fails again and again
goes to a **dead-letter queue** (DLQ) after a few tries, so it does not block the rest, and an alert says so.

- **Feedback:** new items go on a queue, the worker tags them with the model; after 5 failed receives an item goes to
  the DLQ and is marked "failed".
- **Dishpatch:** three queues between the services (kitchen, dispatch, status), each with a DLQ, and one AWS role per
  service that may read only its own queue and write only to the next ones (`terraform/app/services.tf`).

### Sign-in

- **Helpdesk:** the app's own users and tokens (Django, JWT).
- **Feedback:** the app's own admin user, its password in Secrets Manager.
- **Timeledger:** **Cognito**, with a Lambda that puts the tenant into the access token, short tokens, rotating refresh
  tokens.
- **Dishpatch:** Cognito, self-registration off: only the demo users the prepare script makes can sign in.

### Scaling and spot machines (guides 07, 13)

- **Helpdesk** runs a fixed two backend pods, and found why "two pods" is not enough: both landed on one spot node,
  AWS took the node back with two minutes' warning, and for a few seconds no backend pod answered. The fix: a spread rule by node, as a hard rule
  (its notes, "Fix 2"). The lesson is in guide 13.
- **Feedback** killed a node under traffic on purpose (H9): 150 of 150 requests answered, nobody noticed.
- **Timeledger** ran a load test that took the API from 2 to 6 pods (the HPA) and the cluster from 2 to 4 nodes
  (Karpenter), and back.

### Observability and alerts (guide 09)

- Every project's logs go to Loki with no change in the app (Alloy reads the containers' output).
- **Feedback, Timeledger, Dishpatch** ship their Grafana **dashboard** and **alert rules** in git (`k8s/apps/`): a
  PodMonitor tells Prometheus which pods to read.
- **Feedback** found that every request was labelled `route="unmatched"`, so its dashboard was empty for the routes
  (H5). Test a dashboard with real traffic, not only that it loads.
- **Timeledger** caused an alert on purpose to see it fire and resolve.
- **Dishpatch** adds traces (one per order) and the AIOps layer: alerts go to an analyzer that names the most likely
  cause. Its fifteen recorded incidents are the AIOps template's case studies.

### Cost

Each live test was built, tested and torn down the same day; Feedback's whole test cost 1.59 USD. The teardowns found
their own lessons: Dishpatch's teardown waited on a network interface the VPC CNI left behind and on EKS's own
security group, so the template's `teardown.sh` now deletes both by itself (scripts 02).

## The live tests as case studies

The most useful reading in the projects is what went wrong. Read each one like a puzzle: the symptom first, then stop
and guess the cause before you read on.

| Project    | Symptom                                                                              | Cause, in short                                                             | Where                             |
| ---------- | ------------------------------------------------------------------------------------ | --------------------------------------------------------------------------- | --------------------------------- |
| Helpdesk   | the first deploy hung for 5 minutes, then failed                                     | the migration Job's ServiceAccount did not exist yet in the empty namespace | notes, Phase H, Fix 1             |
| Helpdesk   | the app went down a few minutes after a good deploy                                  | both pods on one spot node; AWS took it back                                | notes, Phase H, Fix 2             |
| Feedback   | the app never appeared in the cluster                                                | Argo CD's first sync gave up before the database secret had a value         | notes, H2                         |
| Feedback   | the dashboard showed no routes                                                       | every request labelled `unmatched`                                          | notes, H5                         |
| Timeledger | the first sync passed only at its ninth retry                                        | External Secrets' backoff while a secret got its value late                 | notes, Phase H                    |
| Helpdesk   | a template update merged with no conflict in `teardown.sh`, and the script was wrong | both sides had added the same step in two different places                  | notes, Brought up to the template |
| Timeledger | a browser test green on 31 December, red on 2 January, the same app                  | it expected time logged "this month"; the demo data ended on 30 December    | notes, Brought up to the template |
| Dishpatch  | the teardown waited 15 minutes on a subnet, then on the VPC                          | a leftover CNI network interface; EKS's own security group                  | the template's notes              |

After a project, its fixes went back into the template (the template's `docs/notes.md` lists them per project), so the
next project started further. On 2027-01-02 the three earlier projects took the later fixes too. That loop, a project
finds it, the template fixes it, every project gets it, is the point of building on a template.
