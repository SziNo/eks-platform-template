# ==========================================================================================
# GitHub Actions -> AWS with OIDC federation (md 10): no stored AWS keys in GitHub.
# A workflow gets a short-lived OIDC token from GitHub, AWS STS checks it (provider + trust policy),
# and gives temporary credentials for ONE role.
# ==========================================================================================

locals {
  github_oidc_url  = "https://token.actions.githubusercontent.com"
  github_oidc_host = "token.actions.githubusercontent.com" # condition keys use the host without https://
}

# ---------- The OIDC provider: ONE per account (md 10.2) ----------
# Either we create it, or it already exists (e.g. from another project) and we only look it up.
# If it is looked up, our destroy does NOT delete it (it is not in our state). But if its owner deletes it,
# our CI roles stop working.
resource "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 1 : 0 # exists or not: count, not for_each

  url            = local.github_oidc_url
  client_id_list = ["sts.amazonaws.com"] # the audience: the tokens are meant for AWS STS
  # No thumbprint_list: AWS trusts GitHub's certificate authority directly, the thumbprint is optional now
}

data "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 0 : 1 # the opposite of the resource above

  url = local.github_oidc_url
}

locals {
  # one(): the only element of a 0- or 1-element list (null if empty). Exactly one of the two lists has an element.
  oidc_provider_arn = var.create_oidc_provider ? one(aws_iam_openid_connect_provider.github[*].arn) : one(data.aws_iam_openid_connect_provider.github[*].arn)
}

# ---------- Three CI roles, three situations (md 10.2 "what to give CI") ----------
# The `sub` claim of the GitHub token says WHICH repo and WHICH situation the token is for:
# <prefix>:<situation>. The prefix is repo:owner/repo, or with GitHub's immutable subject (the default
# for new repos) repo:owner@<owner id>/repo@<repo id>: then a renamed or deleted-and-recreated repo
# with the same name does not get in. Live test 2026-12-14: the roles expected the old form, every
# token was refused (Not authorized to perform sts:AssumeRoleWithWebIdentity).
# Note: if a job uses a GitHub environment, `sub` is ...:environment:<name>, NOT the branch.
locals {
  ci_roles = {
    plan = {
      sub = "${var.github_subject_prefix}:pull_request" # terraform plan on pull requests: read-only
    }
    apply = {
      sub = "${var.github_subject_prefix}:environment:${var.github_environment}" # terraform apply, only after approval
    }
    ecr-push = {
      sub = "${var.github_subject_prefix}:ref:refs/heads/main" # build and push images from main
    }
  }
}

# Trust policy = WHO can assume the role (md 4.2): a token from the GitHub provider, for THIS repo + situation
data "aws_iam_policy_document" "ci_trust" {
  for_each = local.ci_roles

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"] # an external OIDC identity with a token (md 4.2)

    principals {
      type        = "Federated" # an external identity provider (md 4.1)
      identifiers = [local.oidc_provider_arn]
    }

    # Both conditions are REQUIRED (md 4.5): without `sub`, EVERY repo on GitHub could assume this role
    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals" # exact match; StringLike only for a pattern with * (e.g. "repo:owner/repo:*")
      variable = "${local.github_oidc_host}:sub"
      values   = [each.value.sub]
    }
  }
}

resource "aws_iam_role" "ci" {
  for_each = local.ci_roles

  name               = "${var.name}-gha-${each.key}" # e.g. szino-project-gha-apply
  assume_role_policy = data.aws_iam_policy_document.ci_trust[each.key].json
}

# ---------- Permission policies = WHAT each role can do ----------

# AWS managed policies: read-only for plan, admin for apply.
# Apply is admin because Terraform creates IAM roles, VPCs, EKS ... a precise least-privilege policy for that
# is very hard to write and maintain (md 10.2: "the infra repo: often admin"). The protection is in the TRUST
# policy instead: only this repo, only the production environment, only after a reviewer approves (phase 6).
resource "aws_iam_role_policy_attachment" "ci" {
  for_each = {
    plan  = "arn:aws:iam::aws:policy/ReadOnlyAccess"
    apply = "arn:aws:iam::aws:policy/AdministratorAccess"
  }

  role       = aws_iam_role.ci[each.key].name
  policy_arn = each.value
}

# plan is read-only, but terraform plan still WRITES the lock file next to the state (use_lockfile, phase 1)
data "aws_iam_policy_document" "plan_state_lock" {
  statement {
    actions   = ["s3:PutObject", "s3:DeleteObject"]
    resources = ["arn:aws:s3:::${var.state_bucket_name}/*.tflock"] # only the lock files, not the state itself
  }
}

resource "aws_iam_role_policy" "plan_state_lock" {
  name   = "terraform-state-lock"
  role   = aws_iam_role.ci["plan"].id
  policy = data.aws_iam_policy_document.plan_state_lock.json
}

# ecr-push: least privilege, only push, only to our repositories.
# No repositories (ecr_repositories = [], e.g. a project whose images go to GHCR): no policy either. A statement
# with an empty resource list is refused by IAM at apply. The role itself stays, with no rights: the scripts and
# the CI secrets expect its ARN, and a role without a policy can do nothing.
data "aws_iam_policy_document" "ecr_push" {
  count = length(var.ecr_repository_arns) > 0 ? 1 : 0

  # docker login: this action cannot be limited to a repository, it is account-wide by design
  statement {
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  # Uploading the image layers and the manifest: only to our repositories
  statement {
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",
      "ecr:BatchGetImage", # docker buildx checks existing images / cache
    ]
    resources = var.ecr_repository_arns
  }
}

resource "aws_iam_role_policy" "ecr_push" {
  count = length(var.ecr_repository_arns) > 0 ? 1 : 0

  name   = "ecr-push"
  role   = aws_iam_role.ci["ecr-push"].id
  policy = data.aws_iam_policy_document.ecr_push[0].json
}

# The policy got a count: an environment built before keeps its policy instead of a destroy and create
moved {
  from = aws_iam_role_policy.ecr_push
  to   = aws_iam_role_policy.ecr_push[0]
}