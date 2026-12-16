# CI/CD 03. A worked example: an ECR module and its workflow, from zero

**The task**, the way an interview might give it: _"Write a Terraform module that creates an ECR repository, and a
GitHub Actions workflow that builds the app's Docker image and pushes it there."_

This guide solves it step by step, the way to do it on a whiteboard: first the questions, then the design, then the
code, then what you would add. It is a small, self-contained version of what this repository does (guide
`infrastructure/05-ecr-github-oidc.md` and `02-the-workflows.md`).

## Step 1: ask before you type

| Question                      | A good default answer, if they leave it to you                       |
| ----------------------------- | -------------------------------------------------------------------- |
| Where does the pipeline run?  | GitHub Actions                                                       |
| How does it get into AWS?     | **OIDC**, no access keys stored in GitHub                            |
| Which branch may push images? | only `main`                                                          |
| How are images tagged?        | the **commit SHA**; repositories immutable                           |
| One app or many?              | design for many (a module with a map / set), build one first         |
| Who creates the AWS side?     | Terraform, applied once by a human (it creates the role CI will use) |
| Is the repo public?           | assume yes: nothing sensitive in logs                                |

Saying these out loud is half of the answer: it shows you think about **identity, least privilege and failure**, not
only syntax.

## Step 2: the design

```mermaid
flowchart LR
    subgraph GH["GitHub"]
        WF["workflow on push to main<br/>permissions: id-token: write"]
    end
    subgraph AWS["AWS (Terraform)"]
        OIDC["IAM OIDC provider<br/>token.actions.githubusercontent.com"]
        ROLE["role: ci-ecr-push<br/>trust: aud = sts, sub = repo:ORG/REPO:ref:refs/heads/main"]
        POL["policy: GetAuthorizationToken (*)<br/>push actions on ONE repository"]
        ECR["ECR repository ORG-app/backend<br/>IMMUTABLE, scan on push, lifecycle"]
    end
    WF -- "1. OIDC token" --> OIDC
    WF -- "2. AssumeRoleWithWebIdentity" --> ROLE
    ROLE --- POL
    WF -- "3. docker push backend:SHA" --> ECR
```

Three Terraform parts: the **repositories** (a module), the **OIDC provider** (once per account), the **CI role**
(trust + permission). One workflow.

## Step 3: the Terraform

### The module: `modules/ecr/`

`modules/ecr/variables.tf`

```hcl
variable "name_prefix" {
  description = "Prefix of every repository name, e.g. the project name."
  type        = string
}

variable "repositories" {
  description = "One repository per image, e.g. [\"backend\", \"frontend\"]."
  type        = set(string)                 # a set: no duplicates, usable in for_each
}

variable "force_delete" {
  description = "true: destroy deletes repositories with images in them (test environments only)."
  type        = bool
}
```

`modules/ecr/main.tf`

```hcl
resource "aws_ecr_repository" "this" {
  for_each = var.repositories
  name     = "${var.name_prefix}/${each.key}"

  image_tag_mutability = "IMMUTABLE"         # a pushed tag never changes: tag with the commit SHA
  image_scanning_configuration {
    scan_on_push = true                       # a free basic vulnerability scan
  }
  encryption_configuration {
    encryption_type = "AES256"
  }
  force_delete = var.force_delete
}

resource "aws_ecr_lifecycle_policy" "this" {
  for_each   = aws_ecr_repository.this
  repository = each.value.name
  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Delete untagged images after 7 days"
        selection    = { tagStatus = "untagged", countType = "sinceImagePushed", countUnit = "days", countNumber = 7 }
        action       = { type = "expire" }
      },
      {
        rulePriority = 2                      # the "any" rule must have the highest number
        description  = "Keep the last 30 images"
        selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 30 }
        action       = { type = "expire" }
      },
    ]
  })
}
```

`modules/ecr/outputs.tf`

```hcl
output "repository_arns" {
  description = "Repository name => ARN (for the CI role's policy)."
  value       = { for k, r in aws_ecr_repository.this : k => r.arn }
}

output "repository_urls" {
  value = { for k, r in aws_ecr_repository.this : k => r.repository_url }
}
```

`modules/ecr/versions.tf`

```hcl
terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0"                      # a module sets a minimum; the root pins
    }
  }
}
```

**What to say while writing it:**

- `for_each` over a **set** of names, not `count`: removing `"backend"` must not shift `"frontend"` to another index.
- **Immutable tags** force a unique tag per build: the commit SHA. "What runs in production?" has an exact answer.
- **Lifecycle policy:** ECR storage costs money and never cleans itself.
- **No repository policy:** pushing and pulling happen in the same account, so identity policies are enough. Another
  account pulling would need a resource-based repository policy (both sides must allow across accounts).
- **Outputs as maps:** the caller picks the ARN by name; the CI role needs them.

### The root: the provider, the OIDC trust, the role

`main.tf`

```hcl
provider "aws" {
  region = var.region
}

module "ecr" {
  source       = "./modules/ecr"
  name_prefix  = var.project
  repositories = ["backend"]
  force_delete = false
}

# --- the GitHub OIDC provider: ONE per AWS account ---
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

# --- the CI role: WHO may assume it ---
data "aws_iam_policy_document" "ci_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["${var.github_subject_prefix}:ref:refs/heads/main"]   # this repo, main only
    }
  }
}

resource "aws_iam_role" "ci_ecr_push" {
  name               = "${var.project}-ci-ecr-push"
  assume_role_policy = data.aws_iam_policy_document.ci_trust.json
}

# --- WHAT it may do ---
data "aws_iam_policy_document" "ecr_push" {
  statement {
    actions   = ["ecr:GetAuthorizationToken"]   # docker login: no resource-level scoping exists
    resources = ["*"]
  }
  statement {
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",
      "ecr:BatchGetImage",                      # to check whether a tag already exists
    ]
    resources = values(module.ecr.repository_arns)
  }
}

resource "aws_iam_role_policy" "ecr_push" {
  name   = "ecr-push"
  role   = aws_iam_role.ci_ecr_push.id
  policy = data.aws_iam_policy_document.ecr_push.json
}

output "ci_role_arn" {
  value = aws_iam_role.ci_ecr_push.arn         # → a GitHub secret (it contains the account ID)
}
```

`variables.tf`

```hcl
variable "project" { type = string }
variable "region" { type = string }

variable "github_subject_prefix" {
  description = "What GitHub writes at the start of the token's sub: gh api repos/<owner>/<repo>/actions/oidc/customization/sub"
  type        = string                          # repo:org/repo, or repo:org@123/repo@456 (immutable subject)
}
```

**What to say while writing it:**

- **Trust vs permission:** two documents. The trust has `principals` (the GitHub provider) and the conditions; the
  permission policy has none (it applies to whoever it is attached to).
- **Both conditions:** without `aud`, a token meant for another service works; without `sub`, **any repository on
  GitHub** could assume this role. `StringEquals`, not `StringLike` with `*`.
- **The `sub` is GitHub's format:** check it with the API (new repositories use the immutable `org@id/repo@id` form;
  a role expecting `org/repo` refuses every token).
- **Least privilege with a reason for the one `*`:** `GetAuthorizationToken` cannot be scoped to a repository.
- **One provider per account:** in an existing account it may already exist; then look it up with
  `data "aws_iam_openid_connect_provider"` instead of creating it.
- **The first apply is by a human:** the role CI uses does not exist before it.

## Step 4: the workflow

`.github/workflows/backend-image.yml`

```yaml
name: backend-image

on:
  push:
    branches: [main]
    paths: [apps/backend/**]                    # build only when the app changed
  workflow_dispatch: {}

permissions: {}                                 # nothing by default

concurrency:
  group: backend-image-${{ github.sha }}
  cancel-in-progress: false

jobs:
  push:
    runs-on: ubuntu-24.04
    timeout-minutes: 30
    permissions:
      contents: read
      id-token: write                           # the OIDC token
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false

      - uses: aws-actions/configure-aws-credentials@dc15517bef6b1d2dbba9c6871a971c61ecfbc08e # v6.3.2
        with:
          role-to-assume: ${{ secrets.AWS_ROLE_ECR_PUSH_ARN }}
          aws-region: ${{ vars.AWS_REGION }}
          role-session-name: backend-image-${{ github.run_id }}
          mask-aws-account-id: true

      - name: Build and push
        env:
          REGION: ${{ vars.AWS_REGION }}
          PROJECT: ${{ vars.PROJECT_NAME }}
          SHA: ${{ github.sha }}
        run: |
          account_id=$(aws sts get-caller-identity --query Account --output text)
          echo "::add-mask::$account_id"
          registry="$account_id.dkr.ecr.$REGION.amazonaws.com"
          image="$registry/$PROJECT/backend:$SHA"

          aws ecr get-login-password --region "$REGION" \
            | docker login --username AWS --password-stdin "$registry"

          if docker manifest inspect "$image" > /dev/null 2>&1; then
            echo "already pushed: $SHA"
            exit 0                              # idempotent: a re-run is green
          fi

          docker build --pull --tag "$image" apps/backend
          docker push "$image"
          echo "### Pushed \`backend:$SHA\`" >> "$GITHUB_STEP_SUMMARY"
```

**What to say while writing it:**

- **`permissions: {}` on top, `id-token: write` only where needed.**
- **Pinned actions** (SHA + version comment), **`persist-credentials: false`**.
- **No environment on this job:** it would change the `sub` to `…:environment:<name>`; the role trusts
  `…:ref:refs/heads/main`.
- **Values through `env:`**, not `${{ }}` inside `run:` (template injection).
- **The SHA tag + "already exists → skip"** make re-runs safe; `--pull` always uses the newest base image.
- **The account ID is masked:** a public repository's logs are public.

## Step 5: what you would add next

Say these as "next steps", in this order of value:

1. **Tests before the image:** a `test` job on pull requests (unit tests, lint, `docker build` without push).
2. **Many apps:** a reusable workflow (`workflow_call` with an `app` input, checked by a regex), or a matrix:

   ```yaml
   strategy:
     matrix:
       app: [backend, frontend]
   ```

3. **A vulnerability gate:** Trivy in CI before the push, on top of ECR's scan on push.
4. **Signing and provenance:** cosign / SLSA attestations for the pushed image.
5. **Deploying the new image (GitOps):** a job after the push writes the tag into the manifest, through a **pull
   request** (a protected `main` refuses direct pushes), and Argo CD syncs after the merge:

   ```yaml
   bump:
     needs: push
     runs-on: ubuntu-24.04
     permissions:
       contents: write                          # push a branch
       pull-requests: write                     # open the PR
     steps:
       - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
         with:
           persist-credentials: true            # this job pushes: here it is needed
       - name: Open a PR with the new image tag
         env:
           GH_TOKEN: ${{ github.token }}
           SHA: ${{ github.sha }}
         run: |
           branch="bump/backend-$SHA"
           git switch -c "$branch"
           sed -i -E "s#(/backend:)[0-9a-f]{40}#\1$SHA#" k8s/apps/backend/deployment.yaml
           git -c user.name=ci -c user.email=ci@users.noreply.github.com commit -am "deploy: backend $SHA"
           git push origin "$branch"
           gh pr create --base main --head "$branch" --title "deploy: backend $SHA" --body "Image tag bump."
   ```

   (A pull request created with the workflow's own token does not trigger other workflows, so the PR checks would not
   run on it: real setups use a GitHub App token for this step.)

## What interviewers look for

| They want to see              | Shown by                                                               |
| ----------------------------- | ---------------------------------------------------------------------- |
| no long-lived secrets         | OIDC, the trust conditions                                             |
| least privilege, with reasons | push actions on one repository; the single `*` explained               |
| awareness of the supply chain | pinned actions, `--pull`, scanning, (signing)                          |
| safe re-runs                  | immutable SHA tags, the "already exists" check, concurrency            |
| security hygiene in YAML      | `permissions: {}`, `persist-credentials: false`, inputs through `env:` |
| a path to production          | the GitOps bump, environments, promotion of the same image             |

## Common mistakes

| Mistake                                                 | Why it is wrong                                                      |
| ------------------------------------------------------- | -------------------------------------------------------------------- |
| `AWS_ACCESS_KEY_ID` in GitHub secrets                   | a key that never expires; OIDC exists for exactly this               |
| a trust policy without `sub` (or `repo:org/*`)          | any repository (or any branch, any PR) can assume the role           |
| `ecr:*` on `*`                                          | the CI could delete every repository of the account                  |
| tagging `latest`                                        | not traceable, not rollback-able, and impossible with immutable tags |
| `uses: actions/checkout@v4`                             | a tag can be moved to other code                                     |
| `${{ github.event.head_commit.message }}` inside `run:` | an attacker-controlled string becomes shell code                     |
| `environment:` on the push job with a `ref`-based trust | the `sub` changes, AWS refuses the token                             |

## More

- `01-how-to-think.md`: the seven questions behind every pipeline.
- `02-the-workflows.md`: the same ideas in this repository, at full size.
- `infrastructure/05-ecr-github-oidc.md`: this repository's ECR module and the three CI roles.
- `docs/eks-jogosultsagok.md`: 4.2 (trust vs permission), 4.5 (conditions), 10 (OIDC federation).
