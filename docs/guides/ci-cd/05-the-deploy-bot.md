# CI/CD 05. The deploy bot: how a GitOps project gets a new version into git

## The problem

With GitOps (guide `04-push-vs-gitops.md`), git is the truth: Argo CD deploys what the manifests say. So a new image
is deployed only when **its tag is written into git**. After a merge, the CI builds the image (tagged with the commit
SHA) and pushes it; then something has to change `newTag:` in the project's `kustomization.yaml`.

The obvious way does not work. The CI has a token of its own, `GITHUB_TOKEN`, but:

- `main` takes only pull requests with green checks (the ruleset of `github-setup.sh`), so the CI cannot push to it;
- a pull request that `GITHUB_TOKEN` opens **runs no workflows** (GitHub's rule, so a workflow cannot start itself in
  a loop), so its required checks never come, and it never merges.

A token of a person would work, but it can do everything that person can, everywhere, for months. The usual answer is
a small **GitHub App**: an identity of its own, with exactly two rights on exactly one repository, whose token lives
for an hour. This is the **deploy bot**.

## How it works

```mermaid
flowchart LR
    A["merge to main<br/>(the app's code)"] --> B["CI: build, test,<br/>push image :sha"]
    B --> C["CI: a token of the bot<br/>(1 hour, 2 rights)"]
    C --> D["the bot's pull request:<br/>newTag = sha"]
    D --> E["the required checks"]
    E --> F["auto-merge"]
    F --> G["Argo CD syncs<br/>(within 3 minutes)"]
```

1. **After a merge**, a job builds the image and pushes it (`...:<the commit SHA>`).
2. **A token of the bot**: `actions/create-github-app-token` turns the App's ID and private key (repository variable
   and secret) into a token valid for an hour, for this repository only, narrowed to the rights the job asks for:
   `contents: write` (a branch and a commit) and `pull-requests: write` (the pull request and its auto-merge).
3. **The bot's pull request** changes only the tag in `k8s/` and turns on auto-merge. Because a GitHub App opened it,
   the workflows run on it like on anyone's pull request.
4. **The checks pass, the ruleset merges it**, Argo CD sees the new commit and rolls the new version out.
5. **No loop:** the bot's pull request changes only `k8s/`, so the build job after its merge finds no app change (or
   the image already there) and the bump job finds the tag already written.

The job itself has `permissions: {}`: everything it does, it does with the bot's token, not with `GITHUB_TOKEN`.

## Making one (once per project, in the browser)

1. **Create the App** with a pre-filled link (put your user and repository in it):

   ```text
   https://github.com/settings/apps/new?name=<you>-<project>-deploy-bot&url=https://github.com/<you>/<repo>&webhook_active=false&public=false&contents=write&pull_requests=write
   ```

   Contents and Pull requests: read and write; no webhook; only on your account.

2. **Install it only on this repository** (the App's page, Install App, "Only select repositories").
3. **Generate a private key** (the App's page, Private keys). It downloads a `.pem` file: this is the bot's password.
4. **Give both to the CI**: the Client ID as a variable (it is not secret), the key as a secret; delete the downloaded
   file **only after** the secret was set:

   ```bash
   gh variable set DEPLOY_BOT_CLIENT_ID --body "<the Client ID, Iv...>" -R <you>/<repo>
   gh secret set DEPLOY_BOT_PRIVATE_KEY -R <you>/<repo> < ~/Downloads/<the key>.pem && rm ~/Downloads/<the key>.pem
   ```

The bump job stays off until the variable exists (`if: vars.DEPLOY_BOT_CLIENT_ID != ''`), so a fresh copy of a
project works before its bot is made.

## Why it is safe enough

| Risk                                 | What limits it                                                                                     |
| ------------------------------------ | -------------------------------------------------------------------------------------------------- |
| the key leaks                        | the bot can only push branches and open pull requests on one repository; `main` still needs checks |
| a token leaks                        | it lives one hour and has the two rights the job asked for                                         |
| the bot deploys something unreviewed | it changes a tag to an image the CI built from `main`, which itself came through reviewed PRs      |
| it runs in a fork                    | the secret is not given to workflows of forks' pull requests                                       |

What the bot cannot replace is the review of the code: it moves an already merged change into the cluster, nothing
else.

## In the projects

**Timeledger** (where the pattern ran live first): `.github/workflows/deploy-api.yml` builds the API's image on GHCR,
then the bot's pull request writes its tag. Its README, step 2, makes the App with the link above.

**Dishpatch** (several images, several manifests): the `app-bump` job of `app-ci.yml` writes one tag into
`k8s/apps/dishpatch/kustomization.yaml` and the Jobs' `kustomization.yaml` files in one pull request. Its live
sessions (2026-12-30 and 31) showed the pattern at work and the three things that can go wrong:

- **A lost key.** The first try deleted the key file after a `gh secret set` that had failed (with two remotes,
  `origin` and `upstream`, `gh` did not write where it should): a new key had to be generated. Hence the order above,
  `rm` only after the secret was set (`&&`), and `-R` naming the repository.
- **The bot's pull request waits.** The ruleset wants a branch up to date with `main`. When another pull request
  merged while the bot's checks ran, the bot's pull request (and on the last day the next human one) had to be brought
  up to date first: `gh pr update-branch <n>`, then the checks again.
- **The change is merged, the cluster still shows the old version.** Argo CD looks at git every 3 minutes; a
  `kubectl -n argocd annotate application <app> argocd.argoproj.io/refresh=normal --overwrite` makes it look now.

## Alternatives

| Instead of a GitHub App                        | Why not here                                                                                                   |
| ---------------------------------------------- | -------------------------------------------------------------------------------------------------------------- |
| a person's fine-grained token                  | tied to a person, lives for months, and the pull requests look like that person's                              |
| a deploy key (SSH) pushing to `main`           | needs a bypass of the ruleset: the tag change would skip the checks                                            |
| Argo CD Image Updater                          | watches the registry and writes the tag itself; one more controller with write access to git, from the cluster |
| Flux's image automation                        | the same idea for Flux; this platform uses Argo CD                                                             |
| the push model (the CI deploys with `kubectl`) | the CI then holds cluster credentials (guide `04-push-vs-gitops.md`)                                           |
