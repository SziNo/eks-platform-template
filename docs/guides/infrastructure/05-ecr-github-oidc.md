# 05. ECR and GitHub OIDC

## The problem

Two things that belong together: a place for the container images (**ECR**), and a way for GitHub Actions to work in
AWS **without any stored AWS key** (OIDC federation, md 10). A key stored in GitHub never expires by itself; if it
leaks (a log, a fork, a compromised action) it is valid until someone notices. With OIDC, every job gets credentials
that expire in about an hour, for exactly one role, and only if the job is the right repo in the right situation.

## The pieces

| Piece                       | Where                                                            | Role                                                      |
| --------------------------- | ---------------------------------------------------------------- | --------------------------------------------------------- |
| ECR repositories            | `terraform/infra/modules/ecr/main.tf`                            | one per image, immutable tags, scan on push               |
| lifecycle policy            | same                                                             | old images are deleted (storage costs money)              |
| the GitHub OIDC provider    | `terraform/infra/modules/github-oidc/main.tf`                    | tells IAM to trust GitHub's tokens (one per account)      |
| three CI roles              | same                                                             | plan (read-only), apply (admin, after approval), ecr-push |
| the subject prefix          | `terraform/infra/terraform.tfvars`: `github_oidc_subject_prefix` | exactly what GitHub writes into `sub`                     |
| the workflows that use them | `.github/workflows/` (the CI/CD guides)                          | `id-token: write`, `configure-aws-credentials`            |

## The picture

```mermaid
sequenceDiagram
    participant WF as GitHub Actions job<br/>(permissions: id-token: write)
    participant GH as GitHub OIDC issuer
    participant STS as AWS STS
    participant IAM as IAM: OIDC provider + role trust
    WF->>GH: give me a token
    GH-->>WF: JWT: sub=repo:owner@id/repo@id:pull_request, aud=sts.amazonaws.com
    WF->>STS: AssumeRoleWithWebIdentity(role, token)
    STS->>IAM: genuine token? (provider) · aud and sub match? (trust)
    IAM-->>STS: yes
    STS-->>WF: temporary credentials (~1 hour) for ONE role
```

## The code

### ECR

`terraform/infra/modules/ecr/main.tf`

```hcl
resource "aws_ecr_repository" "this" {
  for_each = var.repositories
  name     = "${var.name}/${each.key}"            # e.g. my-project/backend

  image_tag_mutability = "IMMUTABLE"               # a pushed tag can never be overwritten
  image_scanning_configuration { scan_on_push = true }
  encryption_configuration { encryption_type = "AES256" }
  force_delete = var.force_delete                  # true only for short-lived test environments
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
        rulePriority = 2                           # "any" must have the LOWEST priority (highest number)
        description  = "Keep only the last 30 images"
        selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 30 }
        action       = { type = "expire" }
      },
    ]
  })
}
```

- **`IMMUTABLE`:** what was deployed is exactly what is in the registry. Consequence: CI tags images with the **commit
  SHA**, never a moving tag like `latest` (and with GitOps, a new SHA in git is how Argo CD learns about a new version,
  guide 10).
- **`jsonencode()`** turns HCL into JSON: no hand-written JSON string. `data "aws_iam_policy_document"` is only for IAM
  policies; a lifecycle policy is another format.
- **No repository policy:** the nodes pull with the node role (`AmazonEC2ContainerRegistryPullOnly`, guide 03) in the
  same account. Only another account would need a resource-based policy on the repository (md 4.4: across accounts,
  both sides must allow).

### The OIDC provider: create or look up

`terraform/infra/modules/github-oidc/main.tf`

```hcl
resource "aws_iam_openid_connect_provider" "github" {
  count          = var.create_oidc_provider ? 1 : 0
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]           # the audience
}

data "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 0 : 1         # the mirror image
  url   = "https://token.actions.githubusercontent.com"
}

locals {
  oidc_provider_arn = var.create_oidc_provider ? one(aws_iam_openid_connect_provider.github[*].arn) : one(data.aws_iam_openid_connect_provider.github[*].arn)
}
```

- **One GitHub provider per account.** In a shared account it may already exist (someone else's): then it is looked up,
  not created, and our destroy never deletes it (it is not in our state). The risk the other way: if its owner deletes
  it, our CI stops working.
- `[*]` (splat) makes a list of 0 or 1 ARNs, `one()` returns its only element (or null).
- No thumbprint any more: AWS trusts GitHub's certificate authority directly.

### Three roles, three situations

```hcl
locals {
  ci_roles = {
    plan     = { sub = "${var.github_subject_prefix}:pull_request" }
    apply    = { sub = "${var.github_subject_prefix}:environment:${var.github_environment}" }
    ecr-push = { sub = "${var.github_subject_prefix}:ref:refs/heads/main" }
  }
}

data "aws_iam_policy_document" "ci_trust" {
  for_each = local.ci_roles
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"                    # an external identity provider
      identifiers = [local.oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"                    # exact match
      variable = "token.actions.githubusercontent.com:sub"
      values   = [each.value.sub]
    }
  }
}

resource "aws_iam_role" "ci" {
  for_each           = local.ci_roles
  name               = "${var.name}-gha-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.ci_trust[each.key].json
}
```

- **`sub` says which repo and which situation.** A pull request job gets `…:pull_request`; a job with
  `environment: production` gets `…:environment:production` (**not** the branch!); a push to `main` gets
  `…:ref:refs/heads/main`. Each role trusts exactly one of them.
- **Both conditions are required** (md 4.5): without `aud`, a token meant for another service would work; without
  `sub`, **every repository on GitHub** could assume the role.
- **The prefix is what GitHub actually sends:** new repositories use the **immutable subject**,
  `repo:<owner>@<owner id>/<repo>@<repo id>`, so a renamed or deleted-and-recreated repo with the same name cannot get
  in. Live test 1 failed on this (`Not authorized to perform sts:AssumeRoleWithWebIdentity`): the roles expected
  `repo:<owner>/<repo>`. Now the prefix comes from `gh api repos/<owner>/<repo>/actions/oidc/customization/sub`, and
  `apply-all.sh` compares the two.
- **A fork cannot use the roles:** its `sub` names the fork, and forks get no OIDC token by default.

### What each role may do

```hcl
resource "aws_iam_role_policy_attachment" "ci" {
  for_each = {
    plan  = "arn:aws:iam::aws:policy/ReadOnlyAccess"
    apply = "arn:aws:iam::aws:policy/AdministratorAccess"
  }
  role       = aws_iam_role.ci[each.key].name
  policy_arn = each.value
}

# plan is read-only, but terraform plan still WRITES the lock file next to the state
data "aws_iam_policy_document" "plan_state_lock" {
  statement {
    actions   = ["s3:PutObject", "s3:DeleteObject"]
    resources = ["arn:aws:s3:::${var.state_bucket_name}/*.tflock"]   # only the lock files
  }
}

resource "aws_iam_role_policy" "plan_state_lock" {
  name   = "terraform-state-lock"
  role   = aws_iam_role.ci["plan"].id
  policy = data.aws_iam_policy_document.plan_state_lock.json
}

data "aws_iam_policy_document" "ecr_push" {
  statement {
    actions   = ["ecr:GetAuthorizationToken"]       # docker login: account-wide by design
    resources = ["*"]
  }
  statement {
    actions = [                                     # (count on the document: no repositories, no policy; below)
      "ecr:BatchCheckLayerAvailability", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload", "ecr:PutImage", "ecr:BatchGetImage",
    ]
    resources = var.ecr_repository_arns             # only our repositories
  }
}
```

| Role       | Permissions                         | Why                                                                                                                                                                                                |
| ---------- | ----------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `plan`     | `ReadOnlyAccess` + write `*.tflock` | anyone with write access can open a PR, and a PR can change the workflow file: the worst case must be reading                                                                                      |
| `apply`    | `AdministratorAccess`               | least privilege for "create IAM, VPC, EKS…" is very hard to maintain; the protection is the **trust** (this repo, this environment, after a human approval). Stronger later: a permission boundary |
| `ecr-push` | push only, only our repositories    | an app pipeline needs nothing else                                                                                                                                                                 |

- **No repositories:** `ecr_repositories = []` (a project whose images go to GHCR, like the second project) means no
  `ecr-push` policy at all (`count = 0`): IAM refuses a statement with an empty resource list. The role stays, with
  no rights, so the scripts and CI secrets that expect its ARN keep working. A `moved` block keeps an existing
  environment's policy when the resource got its `count`.
- **Trust document vs permission document:** both come from `data "aws_iam_policy_document"`. The trust has
  `principals` (WHO may assume); a permission document has none: the principal is whoever it is attached to.
- **Attachment vs inline:** `aws_iam_role_policy_attachment` attaches an existing policy by ARN;
  `aws_iam_role_policy` **is** a policy, living inside one role. The two narrow, project-specific rights are inline.
- **No role has cluster access.** The EKS endpoint accepts only my IP, so a GitHub runner could not reach the API;
  the platform root is applied locally (notes, phase 6, decision 1).

## Permissions in this part

| Identity                 | Bridge (md 6) | Trust                                          | Can                             | Cannot            |
| ------------------------ | ------------- | ---------------------------------------------- | ------------------------------- | ----------------- |
| `<project>-gha-plan`     | outside → AWS | GitHub token, `sub = …:pull_request`           | read everything, lock the state | change anything   |
| `<project>-gha-apply`    | outside → AWS | GitHub token, `sub = …:environment:production` | everything in AWS               | reach the cluster |
| `<project>-gha-ecr-push` | outside → AWS | GitHub token, `sub = …:ref:refs/heads/main`    | push to our repositories        | anything else     |
| the nodes                | (guide 03)    | –                                              | pull from every repository      | push              |

**The real lock on the admin role is on GitHub's side:** any branch could write `environment: production` into a
workflow. What stops it: the environment allows only `main`, needs a reviewer, and admins cannot bypass it
(`scripts/github-setup.sh`).

## Check it

```bash
aws iam list-open-id-connect-providers                                    # token.actions.githubusercontent.com
gh api repos/<owner>/<repo>/actions/oidc/customization/sub                # the prefix GitHub sends
aws iam get-role --role-name <project>-gha-plan \
  --query 'Role.AssumeRolePolicyDocument.Statement[].Condition'           # aud and sub
terraform -chdir=terraform/infra output ci_role_arns
aws ecr describe-repositories --query 'repositories[].[repositoryName,imageTagMutability]' --output table
aws ecr get-lifecycle-policy --repository-name <project>/<app> --query lifecyclePolicyText --output text | jq
```

## When it fails

| Symptom                                                   | Meaning                                                                                                                                                  |
| --------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `Not authorized to perform sts:AssumeRoleWithWebIdentity` | the `sub` does not match: wrong prefix (immutable subject?), an environment on the plan job, a push from another branch; or `id-token: write` is missing |
| `EntityAlreadyExists` for the OIDC provider               | it exists in the account: `create_github_oidc_provider = false`                                                                                          |
| `tag invalid: The image tag … already exists … immutable` | the same SHA pushed twice: the workflow skips existing tags                                                                                              |
| the plan job: `AccessDenied` on `PutObject … .tflock`     | the lock-file policy is missing or names another bucket                                                                                                  |
| destroy fails: "repository contains images"               | `ecr_force_delete = false` (the production setting): working as designed                                                                                 |

## More

- `docs/notes.md`: "Phase 4: ECR and GitHub OIDC", "Phase 6" (how the workflows use the roles), "Live test 1" (problem 1).
- `docs/eks-jogosultsagok.md`: 4.2 (trust vs permission), 4.3 (attached vs inline), 4.5 (conditions), 10 (OIDC federation), 17.1.
- **In the projects** (what the four applications did with it, what their live tests found):
  [images and registries](../the-projects-as-examples.md#images-and-registries-guide-05).
