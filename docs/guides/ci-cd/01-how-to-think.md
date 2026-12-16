# CI/CD 01. How to think about it

This guide is not about this repository's YAML (that is `02-the-workflows.md`). It is about the **questions** that
produce good pipelines, for infrastructure and for applications, so that a new project, or an interview task, starts
from a plan instead of from a blank `.yml` file.

## The basics in five sentences

- **CI (continuous integration):** every change is checked automatically before it is merged: format, lint, test, plan.
- **CD (continuous delivery / deployment):** a merged change reaches an environment through an automated, repeatable
  path, often with a human approval in between (delivery) or without one (deployment).
- **A pipeline is a chain of trust:** who triggered it, which identity it gets, what that identity may touch.
- **Infrastructure pipelines and application pipelines are different animals:** infrastructure changes are rare,
  slow, and dangerous (a wrong `destroy`); application changes are frequent, fast, and easy to roll back.
- **Every step should be safe to run twice** (idempotent): a re-run must never do harm.

## The seven questions

Ask them in this order, for every pipeline you design. Each answer becomes a line of YAML.

| #   | Question                                                                      | Becomes                             | This repo's answer                                                            |
| --- | ----------------------------------------------------------------------------- | ----------------------------------- | ----------------------------------------------------------------------------- |
| 1   | **What starts it?** A PR, a push to main, a tag, a schedule, a button?        | `on:`                               | PR → checks + plan; push to main → apply; manual → image push                 |
| 2   | **What must be true before it runs?** Valid code? A feature flag? Not a fork? | `needs:`, `if:`                     | plan only after `fmt` + `validate`, only if `CI_AWS_ENABLED`, never for forks |
| 3   | **Which identity does it get?**                                               | `permissions:`, OIDC role           | one role per situation (plan, apply, push), no stored keys                    |
| 4   | **What may that identity touch?**                                             | the role's policy                   | read-only on PRs, admin only after approval, push only to our repositories    |
| 5   | **Who approves, and what exactly?**                                           | `environment:`, ruleset             | merge after green checks; the apply waits for a reviewer                      |
| 6   | **What may be seen?** Logs, artifacts, summaries                              | masking, `$GITHUB_STEP_SUMMARY`     | a public repo: never the full plan, values masked                             |
| 7   | **What happens when it fails halfway, or runs twice?**                        | `concurrency`, idempotency, cleanup | apply never cancelled; an existing image tag = skip                           |

## The shape of a pipeline

```mermaid
flowchart LR
    subgraph PR["pull request (untrusted code)"]
        A["cheap checks<br/>fmt · lint · validate · unit tests"] --> B["expensive checks<br/>plan · integration tests<br/>(read-only identity)"]
    end
    PR -- "human: review + merge" --> M["main"]
    subgraph MAIN["after merge (trusted code)"]
        C["build artifacts<br/>image:sha"] --> D{"human approval?"}
        D --> E["deploy / apply<br/>(powerful identity)"]
    end
    M --> MAIN
```

**The rules hidden in this picture:**

- **Cheap first, fail fast.** `fmt` takes seconds; a plan needs AWS. A typo should never cost an AWS call.
- **Untrusted code gets a weak identity.** Anyone who can open a PR can change the workflow file in that PR. So a PR's
  jobs get read-only rights at most, and forks get nothing.
- **The powerful identity lives after the merge, behind a gate.** The apply runs on `main` only, after a human says
  yes, with credentials no PR can reach.
- **Build once, deploy the same artifact.** An image is built from a commit and tagged with its SHA; every
  environment deploys that exact image, never a rebuild.

## How to split the work into workflows

One huge workflow is hard to read and hard to secure. Split along **these** lines:

| Split by                 | Why                                                        | Example                                                         |
| ------------------------ | ---------------------------------------------------------- | --------------------------------------------------------------- |
| **trigger**              | different events, different trust                          | `terraform-pr.yml` (PR) vs `terraform-apply.yml` (push to main) |
| **identity / risk**      | the admin role must not live in a file every PR runs       | apply in its own workflow, with its own environment             |
| **lifecycle**            | infrastructure and applications change at different speeds | the infra workflows vs `ecr-push.yml`                           |
| **reuse**                | the same steps for many apps                               | `ecr-push.yml` as a reusable workflow, a small caller per app   |
| **required vs optional** | a required check must ALWAYS start                         | no `paths:` filter on the PR workflow; the apply may filter     |

And inside a workflow, split into **jobs** where the steps need different rights or can run in parallel (the three
check jobs of the PR workflow need no AWS; only the plan job gets `id-token: write`).

## Identity: no stored keys

```mermaid
flowchart LR
    J["job<br/>permissions: id-token: write"] -- "OIDC token<br/>sub = repo:…:pull_request" --> STS["AWS STS"]
    STS -- "trust policy: aud + sub match?" --> R["ONE role<br/>~1 hour credentials"]
```

- **OIDC federation, never access keys** in secrets: a key never expires by itself; an OIDC credential lasts an hour
  and only for the exact repo and situation in the token's `sub`.
- **One role per situation:** plan (PR), apply (environment), push (main). The `sub` differs in each, so each role
  trusts exactly one.
- **`permissions: {}` at the top**, each job asks only for what it needs; `id-token: write` only on AWS jobs.

## Secrets, variables and public logs

| Kind                    | Readable by                                    | Use for                                                              |
| ----------------------- | ---------------------------------------------- | -------------------------------------------------------------------- |
| repository **variable** | anyone with repo access, and in logs           | non-sensitive configuration: region, project name, feature flags     |
| repository **secret**   | nobody (write-only), `***` in logs             | configuration you do not want in public logs (ARNs with account IDs) |
| **environment** secret  | only jobs of that environment (after approval) | what only the deploy job may see                                     |

- **A public repo has public logs:** never print a plan, a config dump, or `env`. Mask values with `::add-mask::`
  (GitHub masks a secret only as the exact whole string: parts must be masked one by one).
- **Configuration vs credential:** a role ARN is not a credential (you still need a valid OIDC token to use it), but it
  contains the account ID: a secret, to keep it out of logs.

## State and concurrency (infrastructure)

- **Remote state with locking**, so CI and a laptop never write at the same time.
- **One apply at a time, never cancelled:** a cancelled apply leaves half-created resources and a stuck lock.
  `concurrency: { group: apply, cancel-in-progress: false }`.
- **The first apply is local:** the CI roles do not exist before it (chicken and egg).
- **What is approved should be what is applied:** either the exact plan file (sensitive in a public repo), or a fresh
  plan right after the approval with the branch kept up to date (this repo's choice).

## Supply chain

- **Pin actions to a commit SHA**, with the version as a comment: a tag can be moved to malicious code.
- **Pin images to digests** where you can; let Dependabot propose updates, with a cooldown of a few days.
- **Untrusted input never becomes code:** a branch name, a PR title or an input goes through `env:`, never straight
  into `run:` (template injection). Never `pull_request_target` with a checkout of the PR's code.

## From infrastructure to an application

When the application comes onto the platform, a second pipeline appears. With GitOps (guide
`infrastructure/10-gitops-argocd.md`) it looks like this:

```mermaid
flowchart LR
    DEV["push to main<br/>apps/backend/**"] --> CI["app CI<br/>test → build → push<br/>backend:SHA to ECR"]
    CI -- "a PR / commit:<br/>image tag = SHA in k8s/apps/backend/" --> GIT["git"]
    GIT -- "pull" --> ARGO["Argo CD<br/>syncs the cluster"]
```

| Question        | Infrastructure pipeline          | Application pipeline                        |
| --------------- | -------------------------------- | ------------------------------------------- |
| trigger         | PR to `terraform/**`, then merge | push to `apps/<app>/**`                     |
| artifact        | a plan (and the state)           | an image tagged with the SHA                |
| identity in AWS | plan (read), apply (admin)       | ECR push only                               |
| cluster access  | none (platform applied locally)  | **none**: Argo CD pulls                     |
| approval        | environment reviewer             | the PR that changes the tag (or auto-merge) |
| rollback        | revert + apply                   | `git revert` of the tag change              |

**What to think about when the app arrives:**

1. **Tests before the image:** unit tests in the PR, the image only on `main`.
2. **The tag is the SHA**, never `latest` (ECR is immutable; Argo CD would see no change).
3. **Who writes the new tag into git?** The app CI (a commit or a PR to `k8s/apps/<app>/`), or Argo CD Image Updater.
   With a ruleset that forbids direct pushes to `main`, the CI opens a PR (and may auto-merge it).
4. **The app's AWS rights** are a Pod Identity role (guide `infrastructure/04-addons-pod-identity.md`), created in an
   app root (`terraform/app/`), not in the platform.
5. **Environments:** dev, staging, prod as separate folders, branches or clusters: the same image promoted, never rebuilt.

## Interview tips

When the task is "write a Terraform module and a pipeline for X", say the plan out loud before typing:

1. **Clarify:** where does it run (GitHub Actions?), which cloud account, who triggers it, is the repo public?
2. **Draw the chain of trust:** trigger → identity → permissions → resource. Interviewers look for this.
3. **Name the identity mechanism first:** "OIDC, no stored keys, a role that trusts only this repo and branch".
4. **Least privilege with reasons:** "push only to this repository; `GetAuthorizationToken` has no resource-level
   scoping, so that one is `*`".
5. **Safety switches:** `permissions: {}`, pinned actions, `persist-credentials: false`, inputs through `env:`,
   `concurrency`, timeouts.
6. **Idempotency and failure:** "re-running the same commit skips the push; a failed apply leaves the lock, so...".
7. **Then write the code**, smallest working version first, and list the extensions you would add next.

`03-worked-example.md` does exactly this for an ECR module and its workflow.

## A checklist to end with

- [ ] Every workflow: `permissions: {}`, per-job permissions, timeouts, pinned actions.
- [ ] Every AWS job: OIDC, one role, exact `aud` + `sub`.
- [ ] PR jobs: read-only at most; forks and Dependabot without secrets.
- [ ] Deploy jobs: after merge, behind an environment, never cancelled.
- [ ] Logs: nothing sensitive printed; summaries sanitized.
- [ ] Re-runs: safe; artifacts tagged with the SHA.
- [ ] Required checks always start (no path filter on them).
- [ ] The same tool versions locally and in CI.

## More

- `02-the-workflows.md`: this repository's workflows, line by line.
- `03-worked-example.md`: from zero, an ECR module and its workflow.
- `docs/notes.md`: "Phase 6" (every decision and its alternatives, the checklist).
- `docs/eks-jogosultsagok.md`: 10 (OIDC federation), 11.3 (people and machines), 20.1 (GitOps: the CI without cluster rights).
