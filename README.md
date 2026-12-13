# EKS Platform Template

A reusable, production-style **Amazon EKS platform** built with Terraform, designed as a **GitHub template repository**.
Create a new repo from it, add your application, and deploy it to a ready platform.
Built step by step as a learning and portfolio project, with a focus on **understanding AWS and Kubernetes permissions**.

> **Status:** work in progress. See the roadmap below.

## What the platform includes

- **Infrastructure as Code:** Terraform with remote state in S3, split into separate roots and reusable modules
- **EKS access the modern way:** access entries instead of the `aws-auth` ConfigMap
- **Least-privilege pod permissions:** EKS Pod Identity for every component that calls AWS
- **Platform add-ons:** AWS Load Balancer Controller, Karpenter, Gateway API (Envoy Gateway), EBS CSI driver
- **Keyless CI/CD:** GitHub Actions with OIDC federation (no long-lived AWS keys)

## Repository structure

```text
terraform/
├── bootstrap/     S3 bucket for the Terraform remote state (its own small, local state)
├── infra/         VPC, EKS cluster, node groups, IAM, access entries, add-ons, ECR, GitHub OIDC roles
├── platform/      In-cluster add-ons (Helm): LB Controller, Karpenter, Gateway API (Envoy Gateway), gp3 StorageClass
└── modules/       Shared modules used by more than one root: pod-identity-role (AWS permissions for a
                   ServiceAccount), node-role (IAM role of a group of nodes)
apps/              Empty in the template: your application goes here
k8s/               Empty in the template: your application's Kubernetes manifests
.github/workflows/ CI/CD pipelines
docs/              Learning notes: the "why" behind the design
```

Three separate Terraform roots, applied in this order: `bootstrap` → `infra` → `platform` (destroyed in reverse).

## Where to add things

The template contains only working code, no empty placeholder modules. When you build a project on it,
this is where the new parts usually go:

| What you need                                                                          | Where                                                                                    | Notes                                                                                                                                                         |
| -------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Application source code and Dockerfile                                                 | `apps/<app>/`                                                                            | one ECR repository per image: add it to `ecr_repositories`                                                                                                    |
| Kubernetes manifests (Deployment, Service, HTTPRoute)                                  | `k8s/<app>/`                                                                             | label the namespace `gateway-access=true` so its routes can use the public Gateway                                                                            |
| Project resources: database (RDS, DynamoDB), S3 buckets, queues, their security groups | a new root, e.g. `terraform/app/` (own state key)                                        | the choice depends on the project; a separate root keeps the platform untouched and lets you destroy the app part alone                                       |
| AWS permissions for your pods                                                          | in that new root, calling `terraform/modules/pod-identity-role`                          | one role per ServiceAccount, with only the permissions that app needs                                                                                         |
| Cluster access for a person or team                                                    | `terraform/infra/access.tf`                                                              | access entries: cluster admin or namespace scoped                                                                                                             |
| Another in-cluster add-on (ExternalDNS, cert-manager, ...)                             | `terraform/platform/modules/<add-on>/`                                                   | same pattern as the LB controller: IAM via `pod-identity-role` + Helm                                                                                         |
| Another group of nodes (GPU, ARM, Windows)                                             | usually a new Karpenter NodePool; a managed node group in `terraform/infra/modules/eks/` | a NodePool uses the existing Karpenter node role; a managed node group gets its own from `terraform/modules/node-role` (base policies + extra ones if needed) |
| A module used by only one root                                                         | that root's `modules/` folder                                                            | move it to `terraform/modules/` only when a second root needs it                                                                                              |

## Using this template

> Detailed steps will be added as the phases are completed.

1. Create a new repo from the template:

   ```bash
   gh repo create <owner>/<new-repo> --public --template SziNo/eks-platform-template --clone
   ```

2. Set your own values. Copy every `*.example` file to its real name (`terraform.tfvars`, `backend.hcl`)
   and fill it in. The real files are git-ignored. The values that are different in every new repo:

   | Value                          | Where                                                                                               | Note                                                                                                       |
   | ------------------------------ | --------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
   | `project_name`                 | `terraform/bootstrap/` and `terraform/infra/` tfvars                                                | must be the same in both                                                                                   |
   | `public_access_cidrs`          | `terraform/infra/terraform.tfvars`                                                                  | your IP as `/32`: `curl -s https://checkip.amazonaws.com`                                                  |
   | `cluster_admin_principal_arns` | `terraform/infra/terraform.tfvars`                                                                  | your IAM identity: `aws sts get-caller-identity --query Arn --output text`                                 |
   | `github_repo`                  | `terraform/infra/terraform.tfvars`                                                                  | the **new** repo (`owner/repo`): the CI roles trust only this repo                                         |
   | `create_github_oidc_provider`  | `terraform/infra/terraform.tfvars`                                                                  | only one GitHub OIDC provider per AWS account: `aws iam list-open-id-connect-providers` (exists → `false`) |
   | `state_bucket_name`            | `terraform/infra/terraform.tfvars`, `terraform/infra/backend.hcl`, `terraform/platform/backend.hcl` | output of `terraform/bootstrap`                                                                            |
   | `ecr_repositories`             | `terraform/infra/terraform.tfvars`                                                                  | one repository per container image of your app                                                             |
   | `cluster_name`                 | `terraform/platform/terraform.tfvars`                                                               | output of `terraform/infra`: `terraform output -raw cluster_name`                                          |

3. Apply the repository settings. **Settings are not copied from a template**, so run this once in every new repo
   (it is idempotent: safe to run again any time):

   ```bash
   ./scripts/github-setup.sh                  # the repo of the current folder (or: ./scripts/github-setup.sh <owner>/<repo>)
   ```

   | What                     | Setting                                                                                                                                                                            |
   | ------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
   | Security                 | secret scanning + push protection, Dependabot alerts + security updates                                                                                                            |
   | Actions                  | `GITHUB_TOKEN` read-only by default; fork pull requests need approval                                                                                                              |
   | Ruleset `protect-main`   | no deletion, no force push, pull request required (squash merge), required checks: `terraform-checks`, `helm-charts`, `workflow-lint`, `terraform-plan`, branch must be up to date |
   | Environment `production` | you as required reviewer, no admin bypass, only `main` may deploy                                                                                                                  |
   | Variables                | `AWS_REGION`, `PROJECT_NAME` (from `terraform/infra/terraform.tfvars`)                                                                                                             |

   The script prints the result at the end. If the fork approval cannot be set through the API, it says so:
   then set it in the browser (Settings → Actions → General → Approval for running fork pull request workflows
   from contributors → Require approval for all external contributors).

## Roadmap

- [ ] **Phase 0:** repository and Terraform remote state
- [ ] **Phase 1:** network (VPC, subnets across AZs, NAT)
- [ ] **Phase 2:** EKS cluster, managed node group, access entries
- [ ] **Phase 3:** EKS add-ons and Pod Identity
- [ ] **Phase 4:** ECR and GitHub OIDC
- [ ] **Phase 5:** platform: AWS Load Balancer Controller, Karpenter, Gateway API
- [ ] **Phase 6:** Terraform CI/CD (plan on pull requests, apply with approval)

## Projects built from this template

- _Coming soon:_ the first project will be chosen once the template is finished.

## Security notes

This repository is public by design. No secrets, state files or real variable values are committed:
Terraform state lives in S3, real values come from git-ignored `*.tfvars` files, and CI uses short-lived
credentials through OIDC. The CI roles trust only this repository, and each one only in its own situation
(pull request: read-only plan; `production` environment: apply; `main`: image push).

## Learning notes

The design decisions and the theory behind them are in [docs/notes.md](docs/notes.md).
