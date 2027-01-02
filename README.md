# EKS Platform Template

A reusable, production-style **Amazon EKS platform** built with Terraform, designed as a **GitHub template repository**.
Create a new repo from it, add your application, and deploy it to a ready platform.
Built step by step as a learning and portfolio project, with a focus on **understanding AWS and Kubernetes permissions**.

> **Status:** the template code is complete: phases 0-9, the lifecycle scripts and the docs. Every phase ran live,
> the optional observability and GitOps stacks in live test 2. See the roadmap below.

## Projects built from this template

| Project                                                                                   | What it adds on the platform                                                                                                                                                                                                                                                                | Stack                                   | Status                         |
| ----------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------- | ------------------------------ |
| [helpdesk-cloud-native](https://github.com/SziNo/helpdesk-cloud-native)                   | a ticketing app: the frontend on S3 + CloudFront, the API through a CloudFront VPC origin to an **internal** Gateway, RDS, External Secrets, a push deploy through CodeBuild inside the VPC, a Grafana dashboard from the app's logs                                                        | React (TypeScript), Django, PostgreSQL  | done, tested live (2026-12-20) |
| [feedback-insights-cloud-native](https://github.com/SziNo/feedback-insights-cloud-native) | a company's existing customer feedback, tagged by AI (sentiment, topics, urgency) and searchable with filters and trends, not a chatbot; Bedrock from a pod with Pod Identity, background processing, an HPA, GitOps on                                                                     | React, FastAPI, MySQL                   | done, tested live (2026-12-23) |
| [timeledger-cloud-native](https://github.com/SziNo/timeledger-cloud-native)               | a multi-tenant timesheet: sign-in by Cognito with the tenant in the access token, tenants kept apart by PostgreSQL row-level security, GitOps with no ECR at all; the furthest live test so far (Karpenter past two nodes and back, an alert caused on purpose, a rollback by `git revert`) | Angular, Spring Boot (Java), PostgreSQL | done, tested live (2026-12-27) |

Each project keeps its own story in `docs/project-notes.md` (every step, decision and fix) and its check questions in
`docs/project-questions.md`; the platform's learning material stays here. The dates are the live tests; on 2027-01-02
all three were brought up to the template as it is now, and that version is not tested live yet (each README names both
versions).

## Templates built on this template

Not a project with an application: another template that keeps this platform and adds a layer of its own. It is a clone
of this repository with its whole history, so it takes this template's changes with `git merge upstream/main`. How a
project takes them: [Taking the template's later changes](docs/guides/the-projects-as-examples.md#taking-the-templates-later-changes).

| Template                                                                    | What it adds on the platform                                                                                                                                                                                                                                | Status                         |
| --------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------ |
| [aiops-platform-template](https://github.com/SziNo/aiops-platform-template) | an AIOps layer: traces with no change in the app (Tempo, eBPF instrumentation), general alerts per service, and an analyzer that turns an alert into a diagnosis (rules first, then Amazon Nova held to the evidence), scored offline on recorded incidents | done, tested live (2026-12-29) |

## How it was built

Step by step, together with Claude (Anthropic's AI assistant) in a chat, deliberately **not** with Claude Code: no
agent wrote the repository for me. Every piece was planned and discussed first; then I put it in place, ran it,
read the plans and the errors, and checked it, one part at a time, like a puzzle. The goal was to understand every
line, not only to have it. Every decision with its alternatives is in [docs/notes.md](docs/notes.md), and every
phase was tested on a real AWS account (twice end to end, with the bills).

## What the platform includes

- **Infrastructure as Code:** Terraform with remote state in S3, split into separate roots and reusable modules
- **EKS access the modern way:** access entries instead of the `aws-auth` ConfigMap
- **Least-privilege pod permissions:** EKS Pod Identity for every component that calls AWS
- **Platform add-ons:** AWS Load Balancer Controller, Karpenter, Gateway API (Envoy Gateway), EBS CSI driver with a
  default gp3 StorageClass, metrics-server
- **Observability (optional, a toggle):** Prometheus and Grafana for metrics, Loki and Alloy for logs
- **GitOps (optional, a toggle):** Argo CD deploys the project's applications from git (`k8s/apps/`), each in its
  own namespace, never into the platform's
- **Keyless CI/CD:** GitHub Actions with OIDC federation (no long-lived AWS keys)

## Repository structure

```text
terraform/
├── bootstrap/     S3 bucket for the Terraform remote state (its own small, local state)
├── infra/         VPC, EKS cluster, node groups, IAM, access entries, add-ons, ECR, GitHub OIDC roles
├── platform/      In-cluster add-ons (Helm): LB Controller, Karpenter, Gateway API (Envoy Gateway), gp3 StorageClass,
│                  optional observability (Prometheus, Grafana, Loki, Alloy) and GitOps (Argo CD)
├── account/       Optional cost guardian: budget, anomaly detection, leftover check, AI cost summary (local
│                  state; set up once, the teardown does not remove it)
└── modules/       Shared modules used by more than one root: pod-identity-role (AWS permissions for a
                   ServiceAccount), node-role (IAM role of a group of nodes)
apps/              Empty in the template: your application goes here
k8s/apps/          Your applications' Kubernetes manifests, one folder per app (Argo CD deploys them: see its README)
k8s/examples/      Working examples to copy, applied by nothing, checked by CI: scaling/ (a Deployment with an HPA),
                   loadtest/ (a k6 Job in the cluster)
.github/workflows/ CI/CD: checks + plan on pull requests, apply with approval, reusable ECR image push
scripts/           The whole lifecycle: github-setup, cost-estimate, apply-all, github-ci-secrets, smoke-test, teardown,
                   cost-guardian; ui (Grafana, Argo CD), leftovers (what is left in AWS)
docs/              Learning: the learning path (README), guides, notes, the permissions guide, check questions
```

Three separate Terraform roots for the environment, applied in this order: `bootstrap` → `infra` → `platform`
(destroyed in reverse). A fourth, `account`, is independent of them: set up once, it stays (step 9).

## Quick start

For someone who has done it before. Every step is explained below.

```bash
gh repo create <owner>/<new-repo> --public --template SziNo/eks-platform-template --clone && cd <new-repo>
for root in bootstrap infra platform; do cp terraform/$root/terraform.tfvars.example terraform/$root/terraform.tfvars; done
# fill in the three terraform.tfvars files (step 3)
./scripts/cost-estimate.sh         # what these settings cost per hour (no AWS call)
./scripts/github-setup.sh          # repository settings, once per repo
./scripts/apply-all.sh             # build (asks before every apply; answer "y" to connect GitHub Actions)
./scripts/smoke-test.sh            # check
./scripts/teardown.sh              # destroy everything
```

## Step by step, on your AWS account

### 0. What you need

**An AWS account and an identity with admin rights.** The scripts create IAM roles, a VPC, an EKS cluster and an
OIDC trust for GitHub, so the identity needs `AdministratorAccess` (or an equally wide SSO permission set). Do not
use the root user: create an IAM user with MFA, or use IAM Identity Center (SSO).

**Cost.** While it runs, the environment is billed by the hour, and always finish with `./scripts/teardown.sh`.
`./scripts/cost-estimate.sh` reads your tfvars and prints the estimate line by line (no AWS call; `apply-all.sh`
shows it before it asks). The prices are eu-west-1, measured from the bill of live test 2 (Cost Explorer by usage
type: 1.52 USD for 2 h 19 min, everything on):

| Part                                            | USD per hour         | Depends on                                        |
| ----------------------------------------------- | -------------------- | ------------------------------------------------- |
| EKS control plane                               | 0.100                | always                                            |
| 2 system nodes (t3.medium, on-demand) + disks   | 0.097                | always                                            |
| Gateway: NLB + one public IPv4 per zone         | 0.040 (3 zones)      | always                                            |
| NAT gateway + its public IPv4                   | 0.053 **each**       | `az_count`, or 1 with `single_nat_gateway = true` |
| Karpenter                                       | 0 without a workload | `enable_karpenter`                                |
| Observability: 1 spot node + 2 × 10 GB gp3      | ~0.039               | `enable_observability` (needs Karpenter)          |
| GitOps: 1 spot node                             | ~0.037               | `enable_gitops` (needs Karpenter)                 |
| Your apps' Karpenter nodes (`--app-nodes N`)    | ~0.037 each          | your workload                                     |
| Once per build: images through the NAT (4-9 GB) | 0.19-0.43 (once)     | the number of images and node replacements        |

| Setting                         | USD per hour | A day if forgotten |
| ------------------------------- | ------------ | ------------------ |
| everything on, 3 NAT gateways   | ~0.47        | ~11.3              |
| observability, no GitOps, 1 NAT | ~0.33        | ~7.9               |
| the base only, 1 NAT            | ~0.29        | ~7.0               |

The NAT gateways are the biggest switch: one instead of three saves ~0.11 USD an hour (no zone redundancy, fine for
a test). Other regions differ by a few percent; the spot price moves a little every hour. The cost guardian (step 9)
mails you if an environment is left running.

**Spot instances** need the account-wide service-linked role `AWSServiceRoleForEC2Spot` once. Without it Karpenter
silently launches on-demand nodes only (more expensive). `apply-all.sh` checks it and offers to create it (free).

**Service quotas** (new or small accounts can have lower limits). The defaults are usually enough; check them once:

```bash
# Elastic IPs per region: one per NAT gateway (3 with az_count = 3)
aws service-quotas get-service-quota --service-code ec2 --quota-code L-0263D0A3 --query Quota.Value
# vCPUs of running on-demand standard instances (system nodes + Karpenter on-demand)
aws service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A --query Quota.Value
# vCPUs of spot instances (Karpenter spot)
aws service-quotas get-service-quota --service-code ec2 --quota-code L-34B43A08 --query Quota.Value
```

**A shared AWS account** (e.g. a team or learning account in an AWS Organization) works too:

| Shared with others                         | What to do                                                                                                                                                            |
| ------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| IAM names, S3 bucket names                 | pick a `project_name` nobody else uses (every name starts with it)                                                                                                    |
| the GitHub OIDC provider (one per account) | `aws iam list-open-id-connect-providers`: if it exists, `create_github_oidc_provider = false`; our destroy never deletes it                                           |
| quotas (e.g. 5 Elastic IPs per region)     | a region the others do not use is the simplest; `apply-all.sh` checks the free Elastic IPs before the apply                                                           |
| "whose resource is this?"                  | `owner`: an `Owner` tag on everything, also on what the controllers create; `teardown.sh` checks only `Project` + `Owner`                                             |
| the bill and the permissions               | an account-wide budget would watch everyone. Organization policies (SCPs) can deny actions: check with the IAM policy simulator (`aws iam simulate-principal-policy`) |

**A GitHub account** (the repo is created there; the CI is GitHub Actions).

**Tools** on your machine (Linux, macOS or WSL):

| Tool                                     | Version                                          | Install                                                                                                | Check                      |
| ---------------------------------------- | ------------------------------------------------ | ------------------------------------------------------------------------------------------------------ | -------------------------- |
| Terraform                                | 1.16.x (the CI uses 1.16.4)                      | [developer.hashicorp.com/terraform/install](https://developer.hashicorp.com/terraform/install)         | `terraform version`        |
| AWS CLI                                  | v2                                               | [AWS CLI install guide](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) | `aws --version`            |
| kubectl                                  | within one minor version of `kubernetes_version` | [kubernetes.io/docs/tasks/tools](https://kubernetes.io/docs/tasks/tools/)                              | `kubectl version --client` |
| Helm                                     | 3.x (the CI uses 3.22.1)                         | [helm.sh/docs/intro/install](https://helm.sh/docs/intro/install/)                                      | `helm version`             |
| GitHub CLI                               | 2.x                                              | [cli.github.com](https://cli.github.com/)                                                              | `gh --version`             |
| jq, curl, git                            | any recent                                       | Ubuntu / WSL: `sudo apt install -y jq curl git`                                                        | `jq --version`             |
| optional: actionlint, zizmor, shellcheck |                                                  | see [docs/notes.md](docs/notes.md), phase 6                                                            | the same linters as in CI  |

### 1. Log in

```bash
# AWS: an IAM user with access keys ...
aws configure                       # region: the one you will use, e.g. eu-west-1
# ... or IAM Identity Center (SSO)
aws configure sso && aws sso login --profile <profile> && export AWS_PROFILE=<profile>

aws sts get-caller-identity         # who you are: this ARN goes into cluster_admin_principal_arns (step 3)

# GitHub
gh auth login                       # HTTPS, log in with a browser
gh auth status
```

### 2. Create your repo from the template

```bash
gh repo create <owner>/<new-repo> --public --template SziNo/eks-platform-template --clone
cd <new-repo>
```

The new repo has the code and the history of one commit, but **none of the settings** (step 4 adds them).
`--private` works too; some protections (e.g. required reviewers on environments) need a paid GitHub plan
for private repos.

### 3. Fill in your values

```bash
for root in bootstrap infra platform; do
  cp terraform/$root/terraform.tfvars.example terraform/$root/terraform.tfvars   # git-ignored
done
```

Every value is explained in the `.example` files. The ones that are different for everyone:

| Value                          | Where                                 | How to get it                                                                                                                                                                                                                                                                |
| ------------------------------ | ------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `project_name`, `region`       | all three tfvars                      | your choice; must be the same everywhere (`apply-all.sh` checks it). Lowercase, short: it prefixes resource names                                                                                                                                                            |
| `owner`                        | all three tfvars                      | a short handle (not an e-mail), the same everywhere: the `Owner` tag on every resource, also on what the controllers create (Karpenter instances, load balancers, volumes). In a shared AWS account it shows whose they are                                                  |
| `public_access_cidrs`          | `terraform/infra/terraform.tfvars`    | your public IP as `/32`: `curl -s https://checkip.amazonaws.com`. The EKS API accepts only this (`apply-all.sh` checks it)                                                                                                                                                   |
| `cluster_admin_principal_arns` | `terraform/infra/terraform.tfvars`    | `aws sts get-caller-identity --query Arn --output text`. SSO: use the role ARN **without** the `aws-reserved/sso.amazonaws.com/...` path                                                                                                                                     |
| `kubernetes_version`           | `terraform/infra/terraform.tfvars`    | a version in standard support: ``aws eks describe-cluster-versions --query 'clusterVersions[?versionStatus==`STANDARD_SUPPORT`].clusterVersion'``                                                                                                                            |
| `github_oidc_subject_prefix`   | `terraform/infra/terraform.tfvars`    | YOUR new repo as GitHub writes it into its OIDC tokens: `gh api repos/<owner>/<repo>/actions/oidc/customization/sub --jq '.sub_claim_prefix // "repo:<owner>/<repo>"'`. New repos: `repo:owner@<id>/repo@<id>`. The CI roles trust only this repo (`apply-all.sh` checks it) |
| `create_github_oidc_provider`  | `terraform/infra/terraform.tfvars`    | one GitHub OIDC provider per AWS account: `aws iam list-open-id-connect-providers`. Listed `token.actions.githubusercontent.com` → `false`, else `true`                                                                                                                      |
| `state_bucket_name`            | `terraform/infra/terraform.tfvars`    | `<project_name>-tfstate-<account_id>-<region>`; account ID: `aws sts get-caller-identity --query Account --output text`                                                                                                                                                      |
| `ecr_repositories`             | `terraform/infra/terraform.tfvars`    | one per container image, e.g. `["backend", "frontend"]`; a test run: `["app"]`; `[]` if the images live elsewhere (GHCR)                                                                                                                                                     |
| `ecr_force_delete`             | `terraform/infra/terraform.tfvars`    | `true` for short-lived test environments (teardown deletes the images too)                                                                                                                                                                                                   |
| `cluster_name`                 | `terraform/platform/terraform.tfvars` | `<project_name>-eks`                                                                                                                                                                                                                                                         |

`backend.hcl` is written by `apply-all.sh`: nothing to copy.

Optional parts are switched on in `terraform/platform/terraform.tfvars`: `enable_karpenter`, then
`enable_observability` and `enable_gitops` (both need Karpenter: they run on Karpenter nodes, the system nodes have no
room for them). With GitOps, `gitops.repo_url` is YOUR repo, public, as an `https://` URL.

### 4. Repository settings (once per repo)

**Settings are not copied from a template.** The script is idempotent: safe to run again any time.

```bash
./scripts/github-setup.sh
```

| What                     | Setting                                                                                                                                                                            |
| ------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Security                 | secret scanning + push protection, Dependabot alerts + security updates                                                                                                            |
| Actions                  | `GITHUB_TOKEN` read-only by default; fork pull requests need approval                                                                                                              |
| Ruleset `protect-main`   | no deletion, no force push, pull request required (squash merge), required checks: `terraform-checks`, `helm-charts`, `workflow-lint`, `terraform-plan`, branch must be up to date |
| Environment `production` | you as required reviewer, no admin bypass, only `main` may deploy                                                                                                                  |
| Variables                | `AWS_REGION`, `PROJECT_NAME` (from `terraform/infra/terraform.tfvars`)                                                                                                             |

It prints the result at the end. If the fork approval cannot be set through the API, it says so: then Settings →
Actions → General → Approval for running fork pull request workflows → Require approval for all external contributors.

From now on `main` accepts changes only through pull requests: commit on a branch, `gh pr create`, merge when green.

### 5. Build the environment

```bash
./scripts/apply-all.sh
```

| Phase          | What happens                                                                                                                                                                      | Time                               |
| -------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------- |
| checks         | tools, the three tfvars, same project, owner and region, your IP, your identity, free Elastic IPs, the spot role, the CI copy of the tfvars; then the cost estimate: `y` to go on | seconds                            |
| bootstrap      | the S3 bucket for the Terraform state: plan → `y` → apply. Then `backend.hcl` is written, the other roots switch to it                                                            | ~1 min                             |
| infra          | VPC, EKS, the system node group, access entries, add-ons, ECR, the GitHub CI roles: plan → `y` → apply; kubectl configured, waits for the nodes                                   | ~20 min                            |
| GitHub Actions | `y` connects the CI now (step 6), `n` skips it                                                                                                                                    | ~1 min                             |
| platform       | LB controller, Karpenter, Envoy Gateway, gp3, observability and Argo CD if on: plan → `y` → apply; waits for the components                                                       | ~5-8 min (more with observability) |
| summary        | nodes, pods that are not running (should be none), the Gateway address                                                                                                            |                                    |

Read each plan before you type `y`: Enter alone means NO. If something fails, fix it and run the script again:
what already exists is not created twice.

### 6. GitHub Actions (optional)

If you skipped it in step 5:

```bash
./scripts/github-ci-secrets.sh      # the secrets from the Terraform outputs and your tfvars, then CI_AWS_ENABLED=true
```

The secrets are a **copy** of your local values: run it again after you change `terraform/infra/terraform.tfvars`.
Only the infra root is applied by CI; `terraform/platform` stays local (the EKS API accepts only your IP).

**Test the whole path once** with a change that changes nothing:

```bash
git switch -c test/ci
echo "# CI test" >> terraform/infra/main.tf
git commit -am "test: CI path" && git push -u origin test/ci
gh pr create --base main --title "test: CI path" --body "A comment only: the plan must show no changes."
sleep 15 && gh pr checks --watch                       # 4 green checks; terraform-plan now really runs
gh run view $(gh run list --branch test/ci --limit 1 --json databaseId --jq '.[0].databaseId')   # the plan summary
gh pr merge --squash --delete-branch                   # gate 1: you merge

# gate 2: the apply job waits for your approval
sleep 15
run_id=$(gh run list --workflow terraform-apply.yml --limit 1 --json databaseId --jq '.[0].databaseId')
env_id=$(gh api "repos/<owner>/<repo>/environments/production" --jq .id)
gh api -X POST "repos/<owner>/<repo>/actions/runs/$run_id/pending_deployments" \
  -F "environment_ids[]=$env_id" -f state=approved -f comment="reviewed"
gh run watch "$run_id"                                 # plan: no changes, the apply step is skipped
git switch main && git pull
```

(Approving in the browser works too: the run's page → Review deployments.)

### 7. Check that the platform works

```bash
./scripts/smoke-test.sh             # or: --skip-karpenter (no extra EC2 node)
```

| Test                                                                                          | Proves                                      |
| --------------------------------------------------------------------------------------------- | ------------------------------------------- |
| HTTP 200 through the Gateway                                                                  | Gateway → Envoy → NLB (LB controller) → pod |
| a route from a namespace without `gateway-access=true` is refused                             | the Gateway's namespace isolation           |
| a pod writes to a PVC                                                                         | gp3 StorageClass, EBS CSI driver            |
| a pod that only fits on a Karpenter node runs                                                 | Karpenter launches nodes                    |
| you are cluster admin; a ServiceAccount without RBAC cannot read secrets                      | access entries, RBAC                        |
| `kubectl top nodes` returns values                                                            | metrics-server (the HPA's source)           |
| Prometheus scrapes targets, Loki has logs, Grafana answers (only with `enable_observability`) | the observability stack                     |
| Argo CD answers, its ApplicationSet reads your repo (only with `enable_gitops`)               | Argo CD, the repo URL                       |

Everything runs in temporary namespaces and is deleted at the end. `kubectl` works too: `kubectl get pods -A`.

With `enable_observability = true`, Grafana is reachable only from your machine (no load balancer, no public URL).
`./scripts/ui.sh grafana` does it in one step (the password, then the port-forward); by hand:

```bash
terraform -chdir=terraform/platform output -raw grafana_admin_password   # the password (user: admin)
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80
# open http://localhost:3000; Loki is already added as a data source (Explore -> Loki)
```

With `enable_gitops = true`, the Argo CD UI the same way (`./scripts/ui.sh argocd`; the commands are also Terraform
outputs):

```bash
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo   # user: admin
kubectl -n argocd port-forward svc/argo-cd-argocd-server 8080:80
# open http://localhost:8080; every folder of k8s/apps/ is an application here
```

### Where to find what

The platform publishes nothing but the Gateway: every UI is opened from your machine through `kubectl port-forward`,
so it needs no password on the internet, no load balancer and no certificate. **`./scripts/ui.sh urls`** lists what
this build has and how to open each, without printing a password.

| What                                | How you open it                                                                                | Why it is like this                                                                                          |
| ----------------------------------- | ---------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------ |
| Grafana (dashboards, logs, metrics) | `./scripts/ui.sh grafana`, then http://localhost:3000, user `admin`                            | the password is a Terraform output (`grafana_admin_password`); Loki and Prometheus are already data sources  |
| Argo CD (what is deployed from git) | `./scripts/ui.sh argocd`, then http://localhost:8080, user `admin`                             | the password is the Secret Argo CD made itself (`argocd-initial-admin-secret`)                               |
| Prometheus, Alertmanager            | the port-forward commands `ui.sh urls` prints                                                  | usually through Grafana; directly to see a rule's state or the alerts that fire now                          |
| The Gateway (your apps' traffic)    | the address the build's summary and `ui.sh urls` print                                         | internet-facing: callable from anywhere; internal: only from inside the VPC (a pod, CloudFront's VPC origin) |
| A project's website or API          | its `terraform/app` outputs ending in `_url` (Dishpatch: `frontend_url`), also in `ui.sh urls` | a project adds them; its README says who can sign in and with which user                                     |

A website behind CloudFront answers `AccessDenied` until its first deploy has put the files in the bucket.

### 8. Destroy everything

```bash
./scripts/teardown.sh
```

Type the project name once, then it runs on its own (~20-25 minutes): GitHub CI off, the Argo CD applications (if on:
otherwise Argo CD would recreate what is deleted next), project namespaces (volumes, load balancers), Karpenter nodes,
the Gateway (the LB controller deletes its load balancer and security groups), `platform` (with the observability
volumes, if on), `infra`, the state bucket. At the end it checks what could still cost money (instances, volumes, NAT
gateways, Elastic IPs, load balancers). Your local files stay ready for the next run. "The tagging API still lists N
resources" right after it is normal: that API forgets deleted resources only after a while, and the checks above it
ask each service directly. For the full picture, every kind of resource asked one by one (read-only, filtered on the
project's names and tags, so a shared account's other users are never listed):

```bash
./scripts/leftovers.sh              # every section should say "none"
```

### 9. Cost guardian (optional)

A safety net for the money that stays when the environment is gone: `terraform/account/`, outside `apply-all.sh`
and `teardown.sh`. On a **learning account** where nothing should cost anything: apply it before step 5, run its
test after step 8 (`clusters 0, billed_resources 0`), then `./scripts/cost-guardian.sh destroy`. On a long-lived
account it can stay (a few cents a month).

| Part              | What it does                                                                                                                        | Toggle                   |
| ----------------- | ----------------------------------------------------------------------------------------------------------------------------------- | ------------------------ |
| budget            | a monthly limit of the project's costs; mails at 50, 80, 100 % and when the forecast passes the limit                               | `enable_budget`          |
| anomaly detection | a daily mail if costs are unusually high                                                                                            | `enable_anomaly_monitor` |
| leftover check    | every hour: a mail if a cluster runs longer than `leftover_max_hours`, or billed resources are left without a cluster               | `enable_leftover_check`  |
| AI summary        | every Monday: the costs of two weeks by service, summarized by a model on Amazon Bedrock (test the model first: see the `.example`) | `enable_cost_ai_summary` |

**Own account or shared account: `cost_scope`.** One switch decides how the budget, the anomaly monitor and the AI
summary find the project's costs:

| `cost_scope` | Account                                                                 | The costs of the project are                | Anomaly monitor                                                            |
| ------------ | ----------------------------------------------------------------------- | ------------------------------------------- | -------------------------------------------------------------------------- |
| `"tag"`      | your own account, or the management account of an AWS Organization      | the `Project` tag (this root activates it)  | the project only: fine to switch on                                        |
| `"region"`   | a member account of an Organization (a shared learning or work account) | the region (it must be used by nobody else) | the WHOLE account, one per account: leave `enable_anomaly_monitor = false` |

Which one you need: `aws ce list-cost-allocation-tags --tag-keys Project`; an `AccessDeniedException` ("Linked account
doesn't have access to cost allocation tags") means `"region"`. With `"tag"` on a brand-new account the tag has to
appear in the billing data first: run an environment once, wait a day, then apply. The leftover check works the same
in both: it reads the tags of the running resources, and those need no activation.

```bash
cp terraform/account/terraform.tfvars.example terraform/account/terraform.tfvars   # fill in, cost_scope included
./scripts/cost-guardian.sh apply     # plan -> y/N -> apply
# confirm the subscription in the mail AWS sends, then:
./scripts/cost-guardian.sh test      # the Lambda functions send a mail now
```

Budgets and anomaly detection work on billing data (hours late); the leftover check looks at what is running (within
an hour). Cost: a few cents a month (Lambda, one Cost Explorer request a week, the model).

### Working locally without a remote state

Before the first `apply-all.sh`, or after a teardown, there is no state bucket. To plan anyway:

```bash
cd terraform/infra                                     # or terraform/platform
cp backend_override.tf.example backend_override.tf     # teardown.sh does this for you
terraform init -reconfigure
terraform plan
```

**Plan only, never apply in this mode:** a local state next to the real one in S3 would create everything twice.
`apply-all.sh` removes `backend_override.tf` (and stops if a local state has resources in it).
`validate` needs neither: `terraform init -backend=false && terraform validate`.

### When something goes wrong

| Symptom                                                                                           | Likely cause                                                                                                                                     | Fix                                                                                                                                                                                                   |
| ------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `apply-all.sh`: your IP is not in `public_access_cidrs`                                           | your public IP changed                                                                                                                           | update `public_access_cidrs`, run again (and `github-ci-secrets.sh` if CI is connected)                                                                                                               |
| `kubectl`: `You must be logged in to the server (Unauthorized)`                                   | your identity has no access entry                                                                                                                | your ARN in `cluster_admin_principal_arns` (SSO: without the `aws-reserved/...` path), apply infra                                                                                                    |
| infra apply: `EntityAlreadyExists` for the OIDC provider                                          | the account already has one                                                                                                                      | `create_github_oidc_provider = false`                                                                                                                                                                 |
| infra apply: Elastic IP or vCPU limit exceeded                                                    | service quota (step 0)                                                                                                                           | request an increase, or `az_count = 2` / `single_nat_gateway = true` for a test                                                                                                                       |
| teardown: repository not empty (ECR)                                                              | images and `ecr_force_delete = false`                                                                                                            | delete the images, or set it to `true` before the teardown                                                                                                                                            |
| teardown: the VPC delete runs for many minutes                                                    | security groups of the LB controller (`k8s-...`) left in the VPC                                                                                 | `teardown.sh` waits for them and deletes the rest; by hand: `aws ec2 describe-security-groups --filters Name=tag:elbv2.k8s.aws/cluster,Values=<cluster>`, then `delete-security-group`                |
| a PVC stays `Pending`: `no storage class is set`                                                  | no default StorageClass (newer EKS versions do not mark gp2 as default)                                                                          | the platform root creates `gp3` as the default: apply `platform`, check with `kubectl get storageclass`                                                                                               |
| CI plan: `Not authorized to perform sts:AssumeRoleWithWebIdentity`                                | `github_oidc_subject_prefix` is not what the repo sends (e.g. the immutable `owner@id/repo@id` form), or the job's `sub` does not match the role | set it from `gh api .../actions/oidc/customization/sub`, apply infra, run `github-ci-secrets.sh`; see docs/notes.md, phase 6 (OIDC `sub` table)                                                       |
| `gh pr checks`: no checks reported                                                                | GitHub needs a few seconds                                                                                                                       | `sleep 15` and again                                                                                                                                                                                  |
| an apply stops on a 503, a timeout or throttling from an outside server                           | not this code: a chart repository, GitHub's download servers or an AWS API was briefly down                                                      | `apply-all.sh` says so and offers a new plan after a minute; first check `helm list -A -a` for a half-made release (next row)                                                                         |
| an apply says a Helm release name is already in use                                               | an earlier apply failed halfway: the release exists in the cluster (`failed`), but not in Terraform's state                                      | `helm list -A -a` shows it, `helm uninstall <name> -n <namespace>` removes it, then apply again                                                                                                       |
| a merged change does not show in the cluster                                                      | Argo CD looks at git every 3 minutes                                                                                                             | wait, or `kubectl -n argocd annotate application <app> argocd.argoproj.io/refresh=normal --overwrite`; `rollout status` before the sync says "rolled out" at once                                     |
| a pull request with green checks cannot be merged: "14 of 14 required status checks are expected" | the ruleset wants the branch up to date with `main`, and something merged meanwhile (often the deploy bot's own pull request)                    | `gh pr update-branch <n>`, wait for the checks again, then merge; for Dependabot's own pull requests a comment `@dependabot rebase`                                                                   |
| Dependabot reports a vulnerable package but opens no pull request for it                          | an `overrides` (npm) or a pinned version holds it: Dependabot does not change what a project pinned on purpose                                   | raise the pin by hand to the fixed version, regenerate the lock file, run the app's tests                                                                                                             |
| the teardown waits about 20 minutes on a subnet ("Still destroying... subnet-...")                | a network interface the VPC CNI made for a node, left behind when the node was gone first (unattached, "aws-K8S-...")                            | the teardown now deletes such interfaces in the project's VPC while the infra is destroyed; by hand: `aws ec2 delete-network-interface --network-interface-id <eni>` after checking it is "available" |
| then the VPC does not go: "Still destroying... vpc-..."                                           | EKS's own security group (`eks-cluster-sg-<cluster>-...`) is left: the interface above still used it when the cluster was deleted                | the teardown now deletes it too, once the cluster is gone; by hand: `aws ec2 delete-security-group --group-id <sg>`                                                                                   |

More in [docs/notes.md](docs/notes.md): every phase lists its traps and useful commands.

### Day to day without the browser

```bash
gh pr create --base main --title "..." --body "..."
sleep 15 && gh pr checks --watch
gh pr merge --squash --delete-branch
gh run list --limit 10
gh run view <run-id> --log-failed
gh secret list; gh variable list
```

With a second remote (a project that takes this template's changes through `upstream`), `gh` cannot tell which
repository you mean: add `--repo <owner>/<repo>` to the commands that do not take it from the branch (`secret`,
`variable`, `workflow`, `run`), or `export GH_REPO=<owner>/<repo>` once in the terminal. The scripts do this by
themselves, from the `origin` remote. With `--repo`, `gh pr checks` and `gh pr merge` need the pull request's number
too (`gh pr checks 23 --watch --repo <owner>/<repo>`): they no longer take it from the branch.

More in [docs/notes.md](docs/notes.md) (phase 6, "Useful commands").

## Building a project on this template

### Steps

1. **Create the project repo and run steps 1-4 above.** The platform is the same for every project; only the
   values in the tfvars differ (`project_name`, `ecr_repositories`, ...).
2. **Decide the stack and the AWS services** the app needs (database, buckets, queues, e-mail, ...). Write the
   decisions down from the first day in `docs/project-notes.md`: every step in order, each decision with its
   alternatives, how it works, and at the end of every phase the files it added, whole, with their comments. Check
   questions with answers go to `docs/project-questions.md`. The platform's docs (`docs/README.md`, `guides/`,
   `notes.md`, `eks-jogosultsagok.md`) need not be copied: link them here instead, so they are kept up to date in one
   place.
3. **Application code** in `apps/<app>/`, one folder per container image, each with a `Dockerfile`.
   Add every `<app>` to `ecr_repositories` (or set it to `[]` and push to GHCR, as the second project did).
4. **Image builds:** a caller workflow per app (below). The image tag is the git commit SHA.
5. **Project AWS resources** (database, buckets, queues, their security groups) in a **new root**,
   `terraform/app/`: copy the shape of `terraform/infra/` (`versions.tf` with `backend "s3"` and its own
   `key = "app/terraform.tfstate"`, `providers.tf`, variables, `terraform.tfvars.example`, a
   `backend_override.tf.example`). A separate root keeps the platform untouched and can be destroyed alone. The
   scripts and the CI already know it: `apply-all.sh` applies it after the platform once
   `terraform/app/terraform.tfvars` exists (then force-syncs the ExternalSecrets), `teardown.sh` destroys it before
   the Gateway (step 2b), and `terraform-pr.yml` validates it. Add your project's own checks to `apply-all.sh`.
6. **AWS permissions for the pods** in that root: one `terraform/modules/pod-identity-role` call per ServiceAccount,
   with only the actions and resources that app needs (no `*`).
7. **Kubernetes manifests** in `k8s/apps/<app>/` (the folder name is the namespace): Deployment (resource
   requests, liveness/readiness probes), Service, HTTPRoute to the Gateway `public` in namespace `gateway`,
   the ServiceAccount whose name matches the Pod Identity association. No `namespace:` and no Namespace object:
   the rules are in [k8s/apps/README.md](k8s/apps/README.md).
8. **Deploy:** with `enable_gitops = true` a commit is enough: Argo CD creates the namespace (labeled
   `gateway-access=true`) and keeps it in sync with git; CI writes the new image tag (the commit SHA) into the
   manifests. Without GitOps: `kubectl create namespace <app>`, `kubectl label namespace <app> gateway-access=true`,
   `kubectl apply -n <app> -f k8s/apps/<app>/`.
9. **Team access** (optional): `namespace_editors` in `terraform/infra/terraform.tfvars` gives a team's IAM role
   edit rights only in its namespaces.
10. **Test with `smoke-test.sh` and your own checks; tear down** with `teardown.sh` (it deletes every project
    namespace first, so its volumes and load balancers do not stay behind).

A caller workflow for an app's image:

```yaml
# .github/workflows/app-backend.yml
name: app-backend
on:
  push:
    branches: [main]
    paths: [apps/backend/**]
permissions: {}
jobs:
  image:
    permissions:
      contents: read
      id-token: write
    uses: ./.github/workflows/ecr-push.yml
    with:
      app: backend # the folder under apps/ (and the ECR repository <project>/backend)
    secrets: inherit
```

By hand, from `main`: `gh workflow run ecr-push.yml -f app=backend`.

### Where to add things

The template contains only working code, no empty placeholder modules. This is where the new parts of a project usually go:

| What you need                                                                          | Where                                                                                    | Notes                                                                                                                                                            |
| -------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Application source code and Dockerfile                                                 | `apps/<app>/`                                                                            | one ECR repository per image: add it to `ecr_repositories`                                                                                                       |
| Kubernetes manifests (Deployment, Service, HTTPRoute)                                  | `k8s/apps/<app>/`                                                                        | one folder per app, the folder name is the namespace; Argo CD deploys it (`enable_gitops`), see [k8s/apps/README.md](k8s/apps/README.md)                         |
| Autoscaling of an app (HPA)                                                            | the app's manifests, from [k8s/examples/scaling/](k8s/examples/scaling/)                 | the platform gives metrics-server and Karpenter; the app adds the HPA with its own numbers, no `replicas` ([guide 13](docs/guides/infrastructure/13-scaling.md)) |
| Project resources: database (RDS, DynamoDB), S3 buckets, queues, their security groups | a new root, e.g. `terraform/app/` (own state key)                                        | the choice depends on the project; a separate root keeps the platform untouched and lets you destroy the app part alone                                          |
| AWS permissions for your pods                                                          | in that new root, calling `terraform/modules/pod-identity-role`                          | one role per ServiceAccount, with only the permissions that app needs                                                                                            |
| Cluster access for a person or team                                                    | `terraform/infra/access.tf`                                                              | access entries: cluster admin or namespace scoped                                                                                                                |
| Another in-cluster add-on (ExternalDNS, cert-manager, ...)                             | `terraform/platform/modules/<add-on>/`                                                   | same pattern as the LB controller: IAM via `pod-identity-role` + Helm                                                                                            |
| Another group of nodes (GPU, ARM, Windows)                                             | usually a new Karpenter NodePool; a managed node group in `terraform/infra/modules/eks/` | a NodePool uses the existing Karpenter node role; a managed node group gets its own from `terraform/modules/node-role` (base policies + extra ones if needed)    |
| A module used by only one root                                                         | that root's `modules/` folder                                                            | move it to `terraform/modules/` only when a second root needs it                                                                                                 |

### Tips

- **Do not change the platform for one app.** Project needs go into the project's own root, namespace and manifests;
  a platform change (a new add-on, a new NodePool) is a decision for every app on it.
- **Image tags in manifests must exist:** the SHA of the commit where `apps/<app>/` last changed, not the SHA of a
  manifest-only commit (`ImagePullBackOff`).
- **Resource requests on every container:** Karpenter sizes the nodes from them, and an HPA's percent is a percent
  of them; without them pods are packed badly and the HPA never scales.
- **Scaling is two levels:** the HPA adds pods, Karpenter adds nodes for them; one without the other does not scale.
  With `enable_karpenter = false` the apps run on the fixed system nodes: remove `nodeSelector: node-role: apps` from
  their manifests, and nothing adds nodes. The alternatives (Cluster Autoscaler, EKS Auto Mode, Fargate) and what
  each would need here: [guide 13](docs/guides/infrastructure/13-scaling.md).
- **Two replicas on two nodes:** Karpenter's nodes are spot, and AWS takes one back with a 2-minute warning. A
  PodDisruptionBudget only helps while there is time: after 2 minutes the last pod is terminated by force. So spread
  the replicas by node as a rule (`topologyKey: kubernetes.io/hostname`, `whenUnsatisfiable: DoNotSchedule`,
  `matchLabelKeys: [pod-template-hash]`); Karpenter starts a second node for it. Found in the helpdesk's live test,
  where both pods sat on the interrupted node.
- **A deploy must work into an empty namespace:** every object a step uses must be made by that step or an earlier
  one. A migration Job that runs before the app should have its own ServiceAccount in its own folder, not the app's:
  on the first deploy the app's does not exist yet (the helpdesk's first deploy failed this way). A test on a cluster
  where the app already ran hides such an order.
- **Secrets of the app** (database password, API keys) never in git or in plain manifests: AWS Secrets Manager or
  SSM Parameter Store, read with the app's Pod Identity role, or the External Secrets Operator as a platform add-on.
- **HTTPS and DNS** are not in the template (the Gateway listens on HTTP 80): add cert-manager (Let's Encrypt) or an
  ACM certificate on the NLB, and ExternalDNS for the records, as platform add-ons.
- **Least privilege for the app roles:** start from the exact actions, resources and conditions; widen only
  when an `AccessDenied` shows what is missing.
- **Keep the CI rules:** new workflows also get `permissions: {}` at the top, pinned actions, `persist-credentials:
false`; run `actionlint` and `zizmor` before pushing.
- **Costs:** a project that runs longer than a test hour: `single_nat_gateway = true` and `az_count = 2` for
  non-production, Karpenter `limits` as a cost ceiling, `ecr_force_delete = false` for real images.

### The twelve factors

The [twelve-factor app](https://12factor.net) is a checklist for apps that run well on a platform like this one. The
platform gives each factor a place; whether an app meets it is up to the app.

| Factor                 | What the platform gives                                                                                                        | What the app does                                                                   |
| ---------------------- | ------------------------------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------- |
| 1. Codebase            | one repository per project, created from this template, later template changes taken over (`upstream`)                         | one app or a few related ones per repository, deployed from `main`                  |
| 2. Dependencies        | pinned versions everywhere: provider lock files, chart versions in `terraform.tfvars`, actions by commit SHA, images by tag    | its own lock file (package-lock, poetry.lock, pom.xml), a pinned base image         |
| 3. Config              | `terraform.tfvars` out of git, ConfigMaps, Secrets Manager read with Pod Identity (or External Secrets)                        | reads settings from the environment or a mounted file, never from the image         |
| 4. Backing services    | a separate root (`terraform/app/`) for databases, queues, caches; their addresses reach the app as config                      | treats each as a URL and credentials it can be given, no address in the code        |
| 5. Build, release, run | CI builds an image tagged with the commit SHA; the release is that tag in git; Argo CD runs what git says                      | one image for every environment; no build step at start-up                          |
| 6. Processes           | pods are replaced at any time (Karpenter, spot); state belongs in RDS, S3 or a queue                                           | keeps nothing it needs on the local disk or in memory between requests              |
| 7. Port binding        | a Service and an HTTPRoute through the Gateway (internal or internet-facing NLB)                                               | listens on its own port, serves HTTP itself                                         |
| 8. Concurrency         | the HPA adds pods, Karpenter adds nodes for them                                                                               | one Deployment per kind of work (web, worker), resource requests on every container |
| 9. Disposability       | spot nodes with a 2-minute warning, PodDisruptionBudgets, spread by node                                                       | starts fast, stops cleanly on SIGTERM, readiness and liveness probes                |
| 10. Dev/prod parity    | the whole environment from the same Terraform and manifests, built from scratch for each test; only `terraform.tfvars` differs | no "only in production" code paths                                                  |
| 11. Logs               | everything a container writes to stdout goes to Loki (Alloy), searchable in Grafana                                            | writes to stdout, one event per line (JSON is better), no log files                 |
| 12. Admin processes    | one-off Jobs and Argo CD hooks (a migration before the new version), in the app's namespace                                    | ships admin tasks in the same image, run as a Job, not by hand on a pod             |

### Deploying with GitOps: the deploy bot

A project that deploys with Argo CD needs a way for its CI to write the new image tag into git, through a pull
request that runs the required checks. The CI's own token cannot do that (a pull request it opens runs no checks), so
a small GitHub App does it: the **deploy bot**. How it works, how to make one, and what went wrong with it in the
live tests: [docs/guides/ci-cd/05-the-deploy-bot.md](docs/guides/ci-cd/05-the-deploy-bot.md).

### Keeping up with the template

A repo created from a template does not follow it automatically. To bring later template changes in:

```bash
git remote add template https://github.com/SziNo/eks-platform-template.git
git fetch template
git switch -c chore/template-update
git merge template/main --allow-unrelated-histories     # first time only needs the flag; resolve conflicts
gh pr create --base main --title "chore: template update" --body "Changes from eks-platform-template."
```

Or pick single changes: `git cherry-pick <commit>`. Read [docs/notes.md](docs/notes.md) for why each piece is the
way it is before changing it.

A project that removed the platform's docs (step 2 of "Steps") gets them back with every `git merge`: run
`git rm -r docs/guides docs/notes.md docs/eks-jogosultsagok.md` again before the commit, or bring changes in with
`git cherry-pick` instead.

## Roadmap

- [x] **Phase 0:** repository and Terraform remote state
- [x] **Phase 1:** network (VPC, subnets across AZs, NAT)
- [x] **Phase 2:** EKS cluster, managed node group, access entries
- [x] **Phase 3:** EKS add-ons and Pod Identity
- [x] **Phase 4:** ECR and GitHub OIDC
- [x] **Phase 5:** platform: AWS Load Balancer Controller, Karpenter, Gateway API, default gp3 StorageClass
- [x] **Phase 6:** Terraform CI/CD (plan on pull requests, apply with approval)
- [x] **Lifecycle:** scripts (apply-all, smoke-test, teardown) and the first live run
- [x] **metrics-server:** always on (the HPA and `kubectl top`); tested live
- [x] **Phase 7:** cost guardian: budget, anomaly detection, a leftover check, an AI cost summary (optional, toggles); tested live
- [x] **Phase 8:** observability: Prometheus, Grafana, Loki (optional, a toggle); tested live
- [x] **Phase 9:** GitOps with Argo CD for the project's applications (optional, a toggle); tested live
- [x] **Docs:** learning notes, the permissions study guide (Hungarian), a guide per technology, check questions
- [x] **Live test 2:** metrics-server, observability and GitOps together, the open items of live test 1
- [x] **Cost estimate:** `cost-estimate.sh`, the hourly cost by toggle (NAT count, Karpenter, observability, GitOps), from the bill of live test 2
- [x] **First project:** [helpdesk-cloud-native](https://github.com/SziNo/helpdesk-cloud-native), tested live (2026-12-20); its lessons came back as script fixes and README tips
- [x] **Scaling guide:** the HPA and Karpenter together, the alternatives without Karpenter (guide 13), a working HPA example in `k8s/examples/scaling/`, checked by CI
- [x] **Second project:** [feedback-insights-cloud-native](https://github.com/SziNo/feedback-insights-cloud-native) (React, FastAPI, MySQL, Bedrock, an HPA, GitOps), tested live (2026-12-23); its lessons came back as GitOps and CI changes (the sync retry, `restricted` namespaces, dashboards from git, pipefail)
- [ ] **Guide: moving to another AWS account**

**Live test 1 (2026-12-14):** the whole lifecycle ran in AWS: build, CI plan and apply with approval, smoke test
(5/5), teardown. What it found was fixed the same day (pull requests #10-#12): GitHub's immutable OIDC subject,
the missing default StorageClass, the LB controller's security groups at teardown, tags on the system nodes.
Not run live yet: the image push (`ecr-push.yml`). Details in [docs/notes.md](docs/notes.md), "Live test 1".

**Live test 2 (2026-12-17):** everything on (3 NAT gateways, Karpenter, observability, GitOps, the cost guardian):
build, smoke test (12/12), Grafana and Argo CD, GitOps apps from a branch, the CI plan against the live environment,
teardown (9m42s, nothing left). It found five problems that no plan, lint or `helm template` can show, all fixed and
checked live the same day (pull request #32): Karpenter's missing spot service-linked role, a node agent with no room
on a small node, local Helm charts whose changes Terraform did not see, the AppProject blocking Argo CD's own
namespaces, and Argo CD 3's renamed deletion finalizer (applications stuck in "Deleting"). Details in
[docs/notes.md](docs/notes.md), "Live test 2".

## Security notes

This repository is public by design. No secrets, state files or real variable values are committed:
Terraform state lives in S3, real values come from git-ignored `*.tfvars` files, and CI uses short-lived
credentials through OIDC. The CI roles trust only this repository, and each one only in its own situation
(pull request: read-only plan; `production` environment: apply; `main`: image push).

## Learning notes

Start with [docs/README.md](docs/README.md): the learning path. What to read, in which order and how, from the
foundations through every component to the live-test case studies, with check questions for every topic. The
design decisions are in [docs/notes.md](docs/notes.md), the theory of permissions in
[docs/eks-jogosultsagok.md](docs/eks-jogosultsagok.md) (Hungarian), the code explained in [docs/guides/](docs/guides/README.md).

## License

[MIT](LICENSE)
