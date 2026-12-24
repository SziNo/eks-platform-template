# CI/CD 02. The workflows of this repository

## The problem

Every change to the infrastructure must be checked before it is merged, planned against the real AWS account without
risk, and applied only after a human approves it. Container images must be built and pushed without any stored AWS
key. And the repository is **public**: every log line can be read by anyone.

## The pieces

| Piece                      | Where                                   | Runs on                                                      | AWS identity                                 |
| -------------------------- | --------------------------------------- | ------------------------------------------------------------ | -------------------------------------------- |
| PR checks + plan           | `.github/workflows/terraform-pr.yml`    | every PR to `main`                                           | `gha-plan` (read-only), only the plan job    |
| apply                      | `.github/workflows/terraform-apply.yml` | push to `main` (infra or shared modules changed), or by hand | `gha-apply` (admin), after approval          |
| image push                 | `.github/workflows/ecr-push.yml`        | called by a project's workflow, or by hand, from `main`      | `gha-ecr-push` (push only)                   |
| dependency updates         | `.github/dependabot.yml`                | weekly                                                       | none                                         |
| repository settings        | `scripts/github-setup.sh`               | once per repo                                                | none                                         |
| secrets and the AWS switch | `scripts/github-ci-secrets.sh`          | after the first local infra apply                            | none (writes GitHub settings)                |
| the roles                  | `terraform/infra/modules/github-oidc`   | –                                                            | guide `infrastructure/05-ecr-github-oidc.md` |

## The picture

```mermaid
sequenceDiagram
    actor Dev as you
    participant PR as terraform-pr.yml
    participant RS as ruleset (protect-main)
    participant AP as terraform-apply.yml
    participant Env as environment production
    participant AWS
    Dev->>PR: open a PR
    PR->>PR: terraform-checks · helm-charts · workflow-lint (no AWS)
    PR->>AWS: terraform-plan (gha-plan, read-only)
    PR-->>Dev: job summary: Plan: x to add…
    RS-->>Dev: 4 checks green + branch up to date → merge allowed
    Dev->>AP: merge (push to main)
    AP->>Env: the job waits
    Dev->>Env: approve
    Env->>AP: go
    AP->>AWS: plan + apply (gha-apply, admin)
    AP-->>Dev: job summary: Apply complete!
```

## The code

### What all three workflows share

```yaml
permissions: {}                     # no token rights by default; each job asks for what it needs

jobs:
  some-job:
    runs-on: ubuntu-24.04           # pinned, not ubuntu-latest
    timeout-minutes: 10             # the default would be 6 hours
    permissions:
      contents: read
      id-token: write               # ONLY on jobs that go to AWS
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false   # the token does not stay in .git/config
```

- **Actions pinned to a full commit SHA**, the version as a comment: a tag can be moved, a SHA cannot. Dependabot
  updates both.
- **`${{ }}` values go through `env:`**, never straight into `run:`: an attacker-controlled string (a branch name, an
  input) could otherwise become shell code (template injection).

### 1. `terraform-pr.yml`: checks on every pull request

```yaml
on:
  pull_request:
    branches: [main]
    # No `paths:` filter: these checks are REQUIRED; a required check that never starts blocks the PR forever

concurrency:
  group: terraform-pr-${{ github.event.pull_request.number }}
  cancel-in-progress: true          # a new push makes the old run useless
```

**Job 1, `terraform-checks`** (no AWS):

```yaml
- name: terraform fmt
  run: terraform fmt -check -recursive -diff terraform          # the cheapest check first

- name: terraform validate (every root)
  run: |
    for root in bootstrap infra platform account; do
      echo "::group::terraform/$root"
      terraform -chdir="terraform/$root" init -backend=false -input=false   # no state, no credentials
      terraform -chdir="terraform/$root" validate
      echo "::endgroup::"
    done
```

**Job 2, `helm-charts`:** every folder with a `Chart.yaml` under `terraform/` is linted and rendered with its
`ci/*-values.yaml` (our charts get every value from Terraform, so CI needs test values; a chart without them fails).
The same job renders the Kustomize folders with `kubectl kustomize` and checks them with kubeconform:
`k8s/examples/*` always, and a project's `k8s/apps/*` and `k8s/jobs/*` (CRDs such as ExternalSecret and HTTPRoute from
a pinned schema catalog). The job runs with `defaults.run.shell: bash`, which adds `-o pipefail`: GitHub's default
shell has no pipefail, so in `kubectl kustomize ... | kubeconform` a failing kustomize gave kubeconform an empty
input and the step went green (the second project: a file missing from git).

**Job 3, `workflow-lint`:** `actionlint` (syntax, expressions, shellcheck of `run:` blocks; a Docker image pinned by
digest) and `zizmor` (security: injection, unpinned actions, too wide permissions).

**Job 4, `terraform-plan`** (read-only AWS):

```yaml
terraform-plan:
  needs: terraform-checks                       # no AWS call for invalid code
  if: >-
    vars.CI_AWS_ENABLED == 'true' &&
    github.event.pull_request.head.repo.full_name == github.repository &&
    github.actor != 'dependabot[bot]'
  permissions:
    contents: read
    id-token: write                             # ONLY this job gets an OIDC token
  defaults:
    run:
      working-directory: terraform/infra
  steps:
    # ... checkout, setup-terraform
    - uses: aws-actions/configure-aws-credentials@dc15517bef6b1d2dbba9c6871a971c61ecfbc08e # v6.3.2
      with:
        role-to-assume: ${{ secrets.AWS_ROLE_PLAN_ARN }} # zizmor: ignore[secrets-outside-env]
        aws-region: ${{ vars.AWS_REGION }}
        role-session-name: gha-plan-pr-${{ github.event.pull_request.number }}   # visible in CloudTrail
        mask-aws-account-id: true
```

- **The three conditions of `if:`**: the switch `CI_AWS_ENABLED` (the roles exist only after the first local apply;
  the teardown turns it off), **not a fork** (forks get no OIDC token and no secrets, and must not), **not Dependabot**
  (its runs cannot read secrets). A **skipped** required check counts as success, so these PRs are not blocked.
- **No `environment:` here:** an environment would change the token's `sub` to `…:environment:<name>`, and the plan
  role trusts only `…:pull_request`. That is why these secrets are repository secrets (the zizmor comment).

```yaml
- name: Write terraform.tfvars and mask sensitive values
  env:
    INFRA_TFVARS: ${{ secrets.INFRA_TFVARS }} # zizmor: ignore[secrets-outside-env]
  run: |
    account_id=$(aws sts get-caller-identity --query Account --output text)
    echo "::add-mask::$account_id"
    printf '%s\n' "$INFRA_TFVARS" > terraform.tfvars
    { grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' terraform.tfvars || true
      grep -oE '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' terraform.tfvars || true
    } | sort -u | while read -r value; do
      echo "::add-mask::$value"
    done

- name: terraform init
  env:
    STATE_BUCKET: ${{ secrets.STATE_BUCKET }} # zizmor: ignore[secrets-outside-env]
    REGION: ${{ vars.AWS_REGION }}
  run: terraform init -backend-config="bucket=$STATE_BUCKET" -backend-config="region=$REGION"

- name: terraform plan
  run: |
    set +e
    terraform plan -no-color -lock-timeout=5m -detailed-exitcode -out=tfplan > plan.txt 2>&1
    code=$?
    set -e
    if [ "$code" -eq 1 ]; then
      echo "::error::terraform plan failed (last lines below, masked)"
      tail -n 40 plan.txt
      exit 1
    fi
```

- **The git-ignored tfvars comes from one secret** (`INFRA_TFVARS`, the whole file), written to a file on the
  throw-away runner. **`::add-mask::`** registers each sensitive part: GitHub masks a secret only as the exact whole
  string, so the IP inside `["1.2.3.4/32"]` would otherwise be printed.
- **`-detailed-exitcode`:** 0 = no changes, 1 = error, 2 = changes. `set +e` lets the script read the code instead of
  stopping at the first non-zero.
- **The full plan goes to a file, never to the log.** The job summary gets the `Plan:` line and the changed addresses,
  through a `sanitize` function (account ID, IPs, e-mails replaced): resource addresses can contain ARNs.

### 2. `terraform-apply.yml`: after the merge, after approval

```yaml
on:
  push:
    branches: [main]
    paths:                                      # fine here: not a required check
      - terraform/infra/**
      - terraform/modules/**
      - .github/workflows/terraform-apply.yml
  workflow_dispatch: {}

concurrency:
  group: terraform-infra-apply
  cancel-in-progress: false                     # NEVER cancel a running apply

jobs:
  terraform-apply:
    if: vars.CI_AWS_ENABLED == 'true'
    timeout-minutes: 60                         # an EKS cluster alone takes 15-20 minutes
    environment: production                     # the job WAITS here for a reviewer
    permissions:
      contents: read
      id-token: write                           # sub = …:environment:production
    steps:
      # ... checkout, terraform, credentials (environment secret AWS_ROLE_APPLY_ARN), mask, init
      - name: terraform plan
        id: plan
        run: |
          # ... the same as in the PR workflow, then:
          echo "changes=$([ "$code" -eq 2 ] && echo true || echo false)" >> "$GITHUB_OUTPUT"

      - name: terraform apply
        if: steps.plan.outputs.changes == 'true'
        run: terraform apply -no-color -lock-timeout=5m tfplan > apply.txt 2>&1

      - name: Summary
        if: always()                            # also after a failure: show how far it got
```

- **`environment: production`** pauses the job **before it starts**. The environment's settings (set by
  `github-setup.sh`) are the real lock on the admin role: a required reviewer, only `main` may deploy, admins cannot
  bypass. Without them any branch could write `environment: production` into a workflow.
- **The plan runs after the approval**, on the current `main`; it is applied exactly (`apply tfplan`). What was
  reviewed is the PR's plan; "the branch must be up to date" and the concurrency group keep the two close.
- **`$GITHUB_OUTPUT`** passes a value from one step to a later one (`steps.plan.outputs.changes`): no changes, no apply.
- **Only the infra root:** the platform root needs the Kubernetes API, which accepts only my IP; it is applied locally.

### 3. `ecr-push.yml`: a reusable image build

```yaml
on:
  workflow_call:                                # called by another workflow, like a function
    inputs:
      app: { type: string, required: true }
    secrets:
      AWS_ROLE_ECR_PUSH_ARN: { required: true }
  workflow_dispatch:                            # or a button: gh workflow run ecr-push.yml -f app=backend
    inputs:
      app: { type: string, required: true }

concurrency:
  group: ecr-push-${{ inputs.app }}-${{ github.sha }}
  cancel-in-progress: false

jobs:
  ecr-push:
    steps:
      - name: Check the app name
        env:
          APP: ${{ inputs.app }}                # through env, never ${{ }} inside run:
        run: |
          if ! [[ "$APP" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
            echo "::error::app must be lowercase letters, digits and hyphens (got: $APP)"
            exit 1
          fi
      # ... checkout, "apps/$APP/Dockerfile must exist", credentials (gha-ecr-push)
      - name: Build and push
        env:
          APP: ${{ inputs.app }}
          PROJECT: ${{ vars.PROJECT_NAME }}
          REGION: ${{ vars.AWS_REGION }}
          SHA: ${{ github.sha }}
        run: |
          account_id=$(aws sts get-caller-identity --query Account --output text)
          echo "::add-mask::$account_id"
          registry="$account_id.dkr.ecr.$REGION.amazonaws.com"
          image="$registry/$PROJECT/$APP:$SHA"
          aws ecr get-login-password --region "$REGION" | docker login --username AWS --password-stdin "$registry"
          if docker manifest inspect "$image" > /dev/null 2>&1; then
            echo "Image $PROJECT/$APP:$SHA already exists: nothing to do"
            exit 0
          fi
          docker build --pull --tag "$image" "apps/$APP"
          docker push "$image"
```

- **The input is checked before anything uses it:** it goes into a path and a command; `../` or `$( )` would be an
  injection. The regex allows only a safe folder name.
- **Tag = the commit SHA;** the repositories are immutable. **An existing tag means skip:** a re-run of the same commit
  is green, not an error (`docker manifest inspect` needs only `ecr:BatchGetImage`).
- **No environment:** the push role trusts `…:ref:refs/heads/main`; an environment would change the `sub`. A manual run
  from another branch gets another `sub`, and AWS refuses it.

A project calls it with a small workflow per app (`secrets: inherit` passes the repository secrets; a called workflow
sees no secrets unless they are passed):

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
      app: backend
    secrets: inherit
```

### 4. Dependabot

```yaml
updates:
  - package-ecosystem: github-actions
    directory: /
    schedule: { interval: weekly, day: monday, time: "06:00", timezone: Europe/Budapest }
    cooldown: { default-days: 7 }               # a hijacked release is usually pulled within days
    groups:
      github-actions: { patterns: ["*"] }       # one PR for all actions
  - package-ecosystem: terraform
    directories: [/terraform/bootstrap, /terraform/infra, /terraform/platform]
    # ... the same schedule, one PR for the providers
```

Not covered, checked by hand: the Helm chart versions (in tfvars) and the actionlint image digest.

### How the settings and secrets get there

| What                                                                                                     | Set by                                           | Where it lives                   |
| -------------------------------------------------------------------------------------------------------- | ------------------------------------------------ | -------------------------------- |
| ruleset `protect-main`: PR required, 4 checks (bound to the GitHub Actions app), up to date, squash only | `github-setup.sh`                                | repository settings              |
| environment `production`: reviewer, only `main`, no admin bypass                                         | `github-setup.sh`                                | repository settings              |
| variables `AWS_REGION`, `PROJECT_NAME`                                                                   | `github-setup.sh`                                | repository variables             |
| `AWS_ROLE_PLAN_ARN`, `AWS_ROLE_ECR_PUSH_ARN`, `STATE_BUCKET`, `INFRA_TFVARS`                             | `github-ci-secrets.sh`                           | repository secrets               |
| `AWS_ROLE_APPLY_ARN`, `STATE_BUCKET`, `INFRA_TFVARS`                                                     | `github-ci-secrets.sh`                           | `production` environment secrets |
| `INFRA_TFVARS_SHA256`, `CI_AWS_ENABLED`                                                                  | `github-ci-secrets.sh` (`--disable` at teardown) | repository variables             |

## Permissions in this part

| Job                                          | GitHub token                        | OIDC `sub`                 | AWS role       | Can                               |
| -------------------------------------------- | ----------------------------------- | -------------------------- | -------------- | --------------------------------- |
| terraform-checks, helm-charts, workflow-lint | `contents: read`                    | –                          | –              | read the code                     |
| terraform-plan                               | `contents: read`, `id-token: write` | `…:pull_request`           | `gha-plan`     | read the account, lock the state  |
| terraform-apply                              | `contents: read`, `id-token: write` | `…:environment:production` | `gha-apply`    | everything in AWS, after approval |
| ecr-push                                     | `contents: read`, `id-token: write` | `…:ref:refs/heads/main`    | `gha-ecr-push` | push to our repositories          |

None of them can reach the Kubernetes API.

## Check it

```bash
gh pr checks --watch                                   # the 4 checks of the current branch's PR
gh run list --workflow terraform-apply.yml --limit 3
gh api "repos/<owner>/<repo>/actions/runs/<run-id>/pending_deployments"   # what waits for approval
gh variable list && gh secret list && gh secret list --env production
gh api "repos/<owner>/<repo>/rulesets" --jq '.[] | {name, enforcement}'
actionlint && GH_TOKEN=$(gh auth token) pipx run zizmor .github/workflows  # the same linters locally
```

## When it fails

| Symptom                                                   | Meaning                                                                                               |
| --------------------------------------------------------- | ----------------------------------------------------------------------------------------------------- |
| "no checks reported" right after a push                   | GitHub needs seconds: `sleep 15 && gh pr checks --watch`                                              |
| the plan job `skipped`                                    | `CI_AWS_ENABLED` is false (after a teardown), a fork, or Dependabot: working as designed              |
| `Not authorized to perform sts:AssumeRoleWithWebIdentity` | the `sub` does not match the role (immutable subject, an environment on the plan job, another branch) |
| a merge refused                                           | a required check is not green, or the branch is behind `main`: `gh pr update-branch`                  |
| the apply waits forever                                   | nobody approved the environment                                                                       |
| helm-charts: "has no ci/*-values.yaml"                    | a new chart without test values                                                                       |

## More

- `01-how-to-think.md` (the reasons), `03-worked-example.md` (building one from zero).
- `docs/notes.md`: "Phase 6" (decisions 1-8, the security baseline, zizmor, Dependabot, the checklist), "Lifecycle scripts".
- `infrastructure/05-ecr-github-oidc.md`: the roles these workflows assume.
