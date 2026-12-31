# Scripts 02. The scripts, one by one

Every script uses the helpers of `lib/common.sh` (guide `01-bash-and-common.md`): `log`, `info`, `warn`, `fail`,
`require_*`, `confirm`, `tfvar`, `tf`, `tf_apply`. Here: what each script does, in which order, and why.

## The problem

What has to be done in the same order every time, or in every new repository, is a script, not a list of manual
steps. A list can be skipped, mistyped or done in the wrong order; a script checks its preconditions, asks at the right
moments, and can be started again after a failure.

## The pieces

| Script                 | When                                                                                | AWS?              | Asks                                          |
| ---------------------- | ----------------------------------------------------------------------------------- | ----------------- | --------------------------------------------- |
| `github-setup.sh`      | once per repository                                                                 | no                | nothing (idempotent)                          |
| `apply-all.sh`         | every build                                                                         | yes               | `y/N` per root, and once for the cost         |
| `github-ci-secrets.sh` | after the first infra apply (`apply-all.sh` offers it); again after a tfvars change | reads outputs     | nothing                                       |
| `smoke-test.sh`        | after a build                                                                       | reads the cluster | nothing                                       |
| `teardown.sh`          | at the end                                                                          | yes               | once: type the project name                   |
| `cost-guardian.sh`     | once, independently (months)                                                        | yes               | `y/N` for apply, the project name for destroy |

## The picture

```mermaid
flowchart LR
    NEW["new repo"] --> GS["github-setup.sh<br/>(once)"]
    GS --> TV["fill in the tfvars"]
    TV --> AA["apply-all.sh<br/>bootstrap → infra → CI? → platform"]
    AA --> ST["smoke-test.sh<br/>tests 1-8"]
    ST --> TD["teardown.sh<br/>10 steps"]
    TD -. "next time" .-> AA
    AA -. "offers" .-> GCS["github-ci-secrets.sh"]
    TD -. "calls --disable" .-> GCS
    CG["cost-guardian.sh<br/>apply · test · destroy"] -. "independent" .-> AA
```

## `github-setup.sh`: the repository's settings

A template copies files, not settings. This script sets them, and can be run again any time (it creates or updates).

| Step | What                                                                                                               | Why                                              |
| ---- | ------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------ |
| 1    | secret scanning, push protection, Dependabot alerts and fixes                                                      | catch a leaked key, known vulnerabilities        |
| 2    | `GITHUB_TOKEN` read-only; workflows may not approve PRs; fork PRs need approval                                    | least privilege on the GitHub side               |
| 3    | ruleset `protect-main`: no deletion, no force push, PR required, squash only, 4 checks required, branch up to date | the only way to `main` is a checked PR           |
| 4    | environment `production`: you as reviewer, admins cannot bypass, only `main`                                       | the real lock on the admin role                  |
| 5    | variables `AWS_REGION`, `PROJECT_NAME` (from the infra tfvars)                                                     | the workflows need them before any tfvars exists |

```bash
checks_json=$(printf '%s\n' "${REQUIRED_CHECKS[@]}" \
  | jq -R --argjson app "$ACTIONS_APP_ID" '{context: ., integration_id: $app}' | jq -s .)

ruleset_id=$(gh api "repos/$REPO/rulesets" | jq -r --arg name "$RULESET_NAME" '.[] | select(.name == $name) | .id')
if [ -n "$ruleset_id" ]; then
  gh api -X PUT "repos/$REPO/rulesets/$ruleset_id" --input - --silent <<< "$ruleset_json"   # update
else
  gh api -X POST "repos/$REPO/rulesets" --input - --silent <<< "$ruleset_json"              # create
fi
```

- **Idempotent create-or-update:** look it up by name; `PUT` if it exists, `POST` if not. A second `POST` would create
  a duplicate ruleset.
- **JSON built with `jq -n --arg`**, never by gluing strings: quoting is always right.
- **`integration_id`** binds each required check to the GitHub Actions app: nothing else can paint a check with the
  same name green.
- **`--input -` with `<<<`:** the JSON goes in through stdin.

## `cost-estimate.sh`: what the settings cost

```bash
./scripts/cost-estimate.sh                  # the platform as the tfvars describe it
./scripts/cost-estimate.sh --app-nodes 2    # plus 2 Karpenter nodes for the project's own apps
```

```text
    EKS control plane                                     0.100 USD/h
    system nodes: 2 x t3.medium + disks                   0.097 USD/h
    Gateway: NLB + 3 public IPv4 (one per zone)           0.040 USD/h
    NAT gateways: 1 (+ their public IPv4)                 0.053 USD/h
    Karpenter: 1 spot node(s) for observability           0.037 USD/h
    observability volumes: 20 GB gp3                      0.002 USD/h
    TOTAL while it runs                                   0.329 USD/h
    left running for a day                                 7.91 USD
    once per build: images via the NAT (4-9 GB)          0.19-0.43 USD
```

- **Reads the switches, asks nothing:** `az_count`, `single_nat_gateway`, `desired_size` from the infra tfvars;
  `enable_karpenter`, `enable_observability`, `enable_gitops` and the volume sizes from the platform tfvars.
- **The prices are constants**, each with its usage type, measured from the bill of live test 2 (cost / quantity).
  The Pricing API was the alternative: it has no spot prices, is slower and needs an extra right.
- **The decimals in `awk`:** bash knows only whole numbers. One `awk` program gets every value with `-v` and prints
  the lines; `line()` adds each one to the total.
- **The one-off line:** the NAT traffic of a build is not an hourly cost, so it is printed apart.
- `apply-all.sh` runs it in step 0, before the question: the decision is made with the number in front of you.

## `apply-all.sh`: build everything

```text
0. checks          tools · the three tfvars · same project / owner / region · my identity in the admin list (warn)
                   my IP in public_access_cidrs · the OIDC subject vs GitHub · free Elastic IPs · the CI tfvars copy
                   the EC2 Spot service-linked role (Karpenter + spot: missing → offer to create it)
   cost            cost-estimate.sh (line by line) · the cost guardian installed? (warn) · "Build ... now?" [y/N]
1. bootstrap       init · tf_apply (the state bucket)
   remote state    override removed (stop if a local state has resources) · backend.hcl written · init -reconfigure
2. infra           tf_apply (~20 minutes) · cluster_name equal in infra and platform · kubeconfig · nodes Ready
3. GitHub CI       "Connect GitHub Actions now?" [y/N] → github-ci-secrets.sh
4. platform        tf_apply · wait for the LB Controller, Karpenter, Envoy Gateway · the Gateway Programmed
5. summary         nodes · pods that are not Running · the Gateway address
```

**Step 0 fails early**, everything that would break 20 minutes later:

```bash
my_ip=$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')
grep -qF "\"$my_ip/32\"" "$INFRA/terraform.tfvars" \
  || fail "your public IP $my_ip/32 is not in public_access_cidrs (terraform/infra/terraform.tfvars): update it first"
```

```bash
oidc_sub=$(gh api "repos/$repo/actions/oidc/customization/sub")
expected=$(jq -r --arg r "$repo" '.sub_claim_prefix // ("repo:" + $r)' <<< "$oidc_sub")
[ "$oidc_prefix" = "$expected" ] \
  || fail "github_oidc_subject_prefix is \"$oidc_prefix\", but $repo sends \"$expected\": the CI roles would refuse every token"
```

```bash
eip_free=$(( ${eip_quota%.*} - eip_used + eip_ours ))     # ours do not count: on a re-run they exist already
[ "$eip_free" -ge "$nat_count" ] || fail "only $eip_free Elastic IP(s) free in $region …"
```

- **The IP check:** the EKS endpoint accepts only `public_access_cidrs`; with a new home IP the platform root could
  not reach the cluster after a 20-minute infra apply.
- **The OIDC check** is live test 1's lesson: a value GitHub decides is compared with GitHub's answer.
- **The Elastic IP check:** the quota is shared by the whole account; without it the network would fail half-built.
- **The spot role check** is live test 2's lesson: without `AWSServiceRoleForEC2Spot` Karpenter silently launches
  on-demand only. It asks before creating (one-time, account-wide, free); "no" only warns.

```bash
if aws iam get-role --role-name AWSServiceRoleForEC2Spot > /dev/null 2>&1; then
  info "EC2 Spot service-linked role: exists"
elif confirm "The EC2 Spot service-linked role is missing: ... Create it now (one-time, account-wide, free)?"; then
  aws iam create-service-linked-role --aws-service-name spot.amazonaws.com > /dev/null
else
  warn "no EC2 Spot service-linked role: Karpenter launches on-demand nodes only (more expensive)"
fi
```

**The switch to the remote state:**

```bash
if [ -f "$dir/backend_override.tf" ]; then
  if [ -f "$dir/terraform.tfstate" ] && [ "$(jq '.resources | length' "$dir/terraform.tfstate")" -gt 0 ]; then
    fail "$dir/terraform.tfstate has resources: something was applied in local mode. Destroy it there first."
  fi
  rm -f "$dir/backend_override.tf" "$dir/terraform.tfstate" "$dir/terraform.tfstate.backup"
fi
cat > "$dir/backend.hcl" << EOF2
bucket = "$bucket"
region = "$region"
EOF2
tf "$root" init -input=false -reconfigure -backend-config=backend.hcl
```

- **The safety stop:** deleting the override after a local **apply** would lose that state and orphan the resources.
- **`backend.hcl` is generated:** derived data from the bootstrap output, never typed by hand.
- **Safe to run again:** Terraform skips what exists; `tf_apply` asks nothing when a root has no changes.

## `github-ci-secrets.sh`: connect or disconnect CI

```bash
roles=$(tf infra output -json ci_role_arns 2> /dev/null) || fail "no ci_role_arns output: apply terraform/infra first"
plan_arn=$(jq -r '.plan' <<< "$roles")
# ...
gh secret set AWS_ROLE_PLAN_ARN     --repo "$REPO" --body "$plan_arn"
gh secret set INFRA_TFVARS          --repo "$REPO" < "$tfvars"            # the whole file, from stdin
gh secret set AWS_ROLE_APPLY_ARN --env production --repo "$REPO" --body "$apply_arn"
gh variable set INFRA_TFVARS_SHA256 --repo "$REPO" --body "$(tfvars_hash)"
gh variable set CI_AWS_ENABLED      --repo "$REPO" --body true           # LAST: the switch
```

| Where                    | Secrets                                                                      | Read by                                                              |
| ------------------------ | ---------------------------------------------------------------------------- | -------------------------------------------------------------------- |
| repository               | `AWS_ROLE_PLAN_ARN`, `AWS_ROLE_ECR_PUSH_ARN`, `STATE_BUCKET`, `INFRA_TFVARS` | the plan and push jobs (no environment: their `sub` must not change) |
| environment `production` | `AWS_ROLE_APPLY_ARN`, `STATE_BUCKET`, `INFRA_TFVARS`                         | only the approved apply job                                          |

- **The switch comes last:** if anything above failed, the AWS jobs stay off.
- **Values are never printed:** only names; a secret can never be read back anyway.
- **A secret is a copy:** after a tfvars change, run it again (`apply-all.sh` warns with the hash check).
- **`--disable`** (called by `teardown.sh`): `CI_AWS_ENABLED=false` first, then every secret deleted. After a teardown
  they would point to roles and a bucket that no longer exist.

## `smoke-test.sh`: does the platform work?

```text
1. traffic       HTTPRoute (Host: smoke.example) → Gateway → Envoy → NLB → pod: HTTP 200 (up to 5 minutes)
2. isolation     a route from a namespace WITHOUT gateway-access=true → Accepted=False
3. storage       a PVC without storageClassName + a pod that writes to it (default gp3, EBS CSI and its role)
4. Karpenter     a pod with nodeSelector karpenter.sh/nodepool=default → a new node (skip: --skip-karpenter)
5. access        I am cluster admin; a ServiceAccount without RBAC cannot list secrets
6. metrics       kubectl top nodes has values (up to 2 minutes)
7. observability (only if the monitoring namespace exists) Prometheus targets up · Loki has kube-system logs · Grafana healthy
8. GitOps        (only if the argocd namespace exists) Argo CD /healthz · the ApplicationSet read the repo
```

```bash
results=()
failed=0
pass()      { results+=("PASS  $1"); info "PASS: $1"; }
fail_test() { results+=("FAIL  $1"); warn "FAIL: $1"; failed=1; }   # NOT fail: the other tests still run

cleanup() {
  kubectl delete namespace "$NS" "$NS_DENIED" --ignore-not-found --wait=false > /dev/null || true
}
trap cleanup EXIT                                         # also after a failure or Ctrl+C

# ... the tests ...
printf '    %s\n' "${results[@]}"
exit "$failed"                                            # 0 only if every test passed
```

- **`fail_test`, not `fail`:** a failed test is collected, and the script goes on; the exit code at the end says
  whether everything passed.
- **Temporary namespaces, always cleaned up** by the `trap`.
- **Images pinned by digest** (`image:tag@sha256:…`): a tag can be moved.
- **Tests 3 and 2 test the defaults and the denials:** a test that names `gp3` would not have found the missing
  default StorageClass (live test 1); a test of "may" without "may not" proves half of a permission.
- **Tests 7 and 8 use the API server's service proxy** (`kubectl get --raw /api/v1/namespaces/<ns>/services/<svc>:<port>/proxy/…`):
  no port-forward process to start and stop; it needs the `services/proxy` right, which an admin has.

## `teardown.sh`: everything down, in the right order

One question at the start (type the project name), then it runs alone for about 20-25 minutes.

| Step | What                                                                                                                                                                       | Why here                                                                             |
| ---- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------ |
| 1    | `github-ci-secrets.sh --disable`                                                                                                                                           | no CI run against a disappearing environment                                         |
| 2    | Argo CD's ApplicationSets and Applications (stuck ones: finalizers removed after 3 min), then the namespaces                                                               | Argo CD would recreate them; PVCs and load balancers go while their controllers run  |
| 3    | Karpenter NodePools, then wait for the instances                                                                                                                           | they are not in the state                                                            |
| 4    | the Gateways, then wait for the NLB and its security groups                                                                                                                | the LB Controller deletes the SGs a little after the NLB                             |
| 5    | `terraform destroy` platform                                                                                                                                               | the controllers go only now                                                          |
| 6    | leftover check: load balancers, instances (stop), volumes (wait, then warn), LB Controller SGs (delete, retry)                                                             | they would block the VPC delete                                                      |
| 7    | `terraform destroy` infra, with a watcher that deletes the VPC CNI's left-behind interfaces (`aws-K8S-*`, unattached) and then EKS's cluster security group left with them | one left behind by a node kept a subnet alive for 20 minutes (Dishpatch, 2026-12-31) |
| 8    | the state bucket through a temporary override file                                                                                                                         | `prevent_destroy` cannot take a variable                                             |
| 9    | kubeconfig entries removed, `backend_override.tf` back                                                                                                                     | local mode again                                                                     |
| 10   | report: what still costs money (the guardian's own resources left out); the cost guardian reminder                                                                         | exact checks by type first, the lagging tagging API last                             |

```bash
KEEP_NAMESPACES="default kube-system kube-public kube-node-lease gateway envoy-gateway-system monitoring argocd"
for ns in $(kubectl get namespaces -o jsonpath='{.items[*].metadata.name}'); do
  [[ " $KEEP_NAMESPACES " == *" $ns "* ]] && continue      # a platform namespace: Terraform deletes it
  kubectl delete namespace "$ns" --timeout=10m
done
```

```bash
trap "rm -f '$TEARDOWN_OVERRIDE'" EXIT                    # removed even if a step fails
cat > "$TEARDOWN_OVERRIDE" << 'EOF2'
resource "aws_s3_bucket" "tfstate" {
  force_destroy = true
  lifecycle {
    prevent_destroy = false
  }
}
EOF2
tf bootstrap apply -input=false -auto-approve -target=aws_s3_bucket.tfstate
tf bootstrap destroy -input=false -auto-approve
```

- **The rule behind the order:** delete what a controller created **while that controller still runs**, and wait for
  the result, not for the command (live test 1, problem 3).
- **A wait needs a way out** (live test 2): an Argo CD Application with a finalizer Argo CD ignores would block step 2
  forever. After 3 minutes the teardown removes the finalizers that are left, with a warning:

```bash
if ! kubectl wait applications.argoproj.io --all --all-namespaces --for=delete --timeout=3m > /dev/null 2>&1; then
  for app in $(kubectl get applications.argoproj.io --all-namespaces -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" "}{end}'); do
    warn "Argo CD did not delete the Application $app in 3 minutes: removing its finalizers ..."
    kubectl -n "${app%%/*}" patch applications.argoproj.io "${app#*/}" --type merge -p '{"metadata":{"finalizers":null}}'
  done
fi
```

`${app%%/*}` cuts everything from the first `/` (the namespace), `${app#*/}` everything up to it (the name).

- **Every step checks first** (does the cluster exist? the bucket? the CRD?): a teardown interrupted at any point can
  be started again.
- **`-auto-approve` here, but not in `apply-all.sh`:** the one deliberate confirmation (the project name) covers the
  whole teardown; sitting next to a 20-minute run to press `y` ten times would add nothing.
- **The `KEEP_NAMESPACES` list** must match `platform_namespaces` in `terraform/platform/modules/gitops/apps.tf`.
  A project's own namespaces (`gitops.extra_denied_namespaces`, e.g. `external-secrets`) are added to it in the
  project, when its teardown destroys them with its own Terraform.

## `ui.sh`: Grafana or Argo CD from your machine, and what this build has

`./scripts/ui.sh grafana` or `./scripts/ui.sh argocd`: the user and the password from their real source (Grafana's is
a Terraform output, Argo CD's a Secret it made), then `kubectl port-forward` until Ctrl+C. Nothing is published.

`./scripts/ui.sh urls` forwards nothing and prints no password: it lists what this build has and the command that
opens each (Grafana, Prometheus, Alertmanager, Argo CD), the Gateway's address and whether it can be reached from your
machine, and a project's own addresses: every output of `terraform/app` whose name ends in `_url` (Dishpatch: its
website, `frontend_url`). It came from the live tests, where the same three questions came up every time: what is
running, how do I open it, and where is the website.

## `leftovers.sh`: what is really left

Read-only, after the teardown (or any time): every kind of resource asked directly (instances, volumes, load
balancers, the VPC and NAT, RDS, CloudFront, Cognito, secrets, S3, ECR, Lambda, SNS, schedules, budgets, log groups,
IAM), filtered on the project's names and the `Project`/`Owner` tags. Why not the tagging API alone: it forgets late,
and right after a teardown it still lists deleted resources (40 in the third project's live test, none of them real).

## The optional app root in `apply-all.sh` and `teardown.sh`

A project's own AWS parts live in `terraform/app` (README, "Building a project"). Both scripts take part only when the
root is configured: `apply-all.sh` applies it after the platform once `terraform/app/terraform.tfvars` exists, then
force-syncs every ExternalSecret (a secret that got its value only now is read again at once, not after External
Secrets' backoff) and offers `github-ci-secrets.sh` again; `teardown.sh` destroys it in step 2b, after Argo CD's
applications and before the Gateway (its data sources must still find the cluster and the NLB). A project adds its
own checks to `apply-all.sh` (the projects so far: an internal Gateway, GitOps on).

## `cost-guardian.sh`: its own life cycle

```bash
case "${1:-}" in
  plan)    init; tf account plan -input=false ;;
  apply)   init; tf_apply account ;;                          # then confirm the subscription mail
  test)    # each function with {"test": true}: a mail even if all is well
           for name in $(jq -r '.[]' <<< "$functions"); do
             aws lambda invoke --function-name "$name" --cli-binary-format raw-in-base64-out \
               --payload '{"test": true}' /dev/stdout | jq -c . || true
           done ;;
  destroy) read -r -p "Type the project name to confirm: " answer
           [ "$answer" = "$project" ] || fail "not confirmed: nothing was removed"
           init; tf account destroy -input=false -auto-approve ;;
  *)       fail "usage: $0 plan | apply | test | destroy" ;;
esac
```

- **It refuses to run** if `project_name`, `owner` or `region` differ from the infra tfvars: it would watch another
  project's resources.
- **Never part of `apply-all.sh` or `teardown.sh`:** it must keep running when the environment is gone. They only
  remind (`cost_guardian_installed`).

## Check it

```bash
bash -n scripts/*.sh scripts/lib/common.sh && (cd scripts && shellcheck -x ./*.sh lib/*.sh)
./scripts/github-setup.sh                         # a second run: "updated", "already there"
./scripts/smoke-test.sh --skip-karpenter          # 7 PASS lines (8 with GitOps), exit code 0
echo $?
```

## When it fails

| Symptom                                                                | Meaning                                                                                            |
| ---------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------- |
| `apply-all.sh`: "your public IP … is not in public_access_cidrs"       | a new IP: update the infra tfvars (and run `github-ci-secrets.sh` afterwards)                      |
| `apply-all.sh`: "… has resources: something was applied in local mode" | an apply ran with the override: destroy it in local mode first                                     |
| `apply-all.sh`: "github_oidc_subject_prefix is …, but … sends …"       | set the prefix to what GitHub sends                                                                |
| `teardown.sh` stops at step 6 with load balancers or instances         | a controller could not clean up: delete them (the message lists them), then run it again           |
| `teardown.sh` warns about unattached volumes                           | a PVC's volume was left: check and delete it (billed)                                              |
| `smoke-test.sh` test 1 times out                                       | the NLB's DNS or targets need more time, or the Gateway has no address (guide `infrastructure/08`) |

## More

- `01-bash-and-common.md`: every construct and helper used here.
- `docs/notes.md`: "Lifecycle scripts", "Live test 1".
- The infrastructure guides: what each step builds or deletes.
