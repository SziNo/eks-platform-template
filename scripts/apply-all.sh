#!/usr/bin/env bash
# ==========================================================================================
# Build the whole environment: bootstrap -> infra -> (GitHub CI) -> platform -> app.
# app (terraform/app: a project's own AWS parts, e.g. a database, a CDN, secrets) only if
# terraform/app/terraform.tfvars exists. The template has no app root: it builds the platform alone.
# Every root: plan to a file, you see it, you approve it, exactly that plan is applied (no auto-approve).
# Safe to run again: Terraform does not create what already exists, so after a failure just start it again.
# Needs: terraform, aws (logged in), kubectl, helm, jq, curl, git; gh only for the CI step.
# Before: terraform.tfvars in the roots (from the *.example files), scripts/github-setup.sh once.
#
# Usage:  ./scripts/apply-all.sh
# Then:   ./scripts/smoke-test.sh     and at the end     ./scripts/teardown.sh
# ==========================================================================================
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

BOOTSTRAP="$TF_DIR/bootstrap"
INFRA="$TF_DIR/infra"
PLATFORM="$TF_DIR/platform"
APP="$TF_DIR/app"
# The project's own root takes part only when it is configured. Decided once, here: every later step asks $with_app.
with_app=false
[ -f "$APP/terraform.tfvars" ] && with_app=true

# ---------- 0. Preconditions: everything that would otherwise fail in the middle of a 20-minute apply ----------
log "Checks"
require_tools terraform aws kubectl helm jq curl git
require_aws
info "$(terraform version | head -n 1)"

for dir in "$BOOTSTRAP" "$INFRA" "$PLATFORM"; do
  [ -f "$dir/terraform.tfvars" ] || fail "$dir/terraform.tfvars not found: copy terraform.tfvars.example and fill it in"
done

project=$(tfvar "$BOOTSTRAP/terraform.tfvars" project_name)
owner=$(tfvar "$BOOTSTRAP/terraform.tfvars" owner)
region=$(tfvar "$BOOTSTRAP/terraform.tfvars" region)
roots_to_compare=("$INFRA" "$PLATFORM")
[ "$with_app" = true ] && roots_to_compare+=("$APP")
for dir in "${roots_to_compare[@]}"; do
  for name in project_name owner region; do
    [ "$(tfvar "$dir/terraform.tfvars" "$name")" = "$(tfvar "$BOOTSTRAP/terraform.tfvars" "$name")" ] \
      || fail "$name differs in $dir/terraform.tfvars and terraform/bootstrap/terraform.tfvars"
  done
done
info "project: $project, owner: $owner, region: $region"
if [ "$with_app" = true ]; then
  info "the project's own root (terraform/app) is configured: it is built after the platform"
else
  info "no terraform/app/terraform.tfvars: the platform only"
fi

# Without an access entry for you, kubectl gets 401 after the apply (md 7). SSO session ARNs look
# different from the role ARN in the tfvars, so only a warning.
caller=$(aws sts get-caller-identity --query Arn --output text)
grep -qF "\"$caller\"" "$INFRA/terraform.tfvars" \
  || warn "you ($caller) are not in cluster_admin_principal_arns: kubectl and the platform root need cluster access"

# The EKS endpoint accepts only public_access_cidrs: with a new IP the platform root cannot reach the cluster
my_ip=$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')
grep -qF "\"$my_ip/32\"" "$INFRA/terraform.tfvars" \
  || fail "your public IP $my_ip/32 is not in public_access_cidrs (terraform/infra/terraform.tfvars): update it first"
info "public IP $my_ip/32 is allowed"

# The CI roles trust only tokens whose `sub` starts with github_oidc_subject_prefix. GitHub decides the format
# (immutable subject: repo:owner@id/repo@id), so compare it with what this repository really sends.
oidc_prefix=$(tfvar "$INFRA/terraform.tfvars" github_oidc_subject_prefix)
[ -n "$oidc_prefix" ] || fail "github_oidc_subject_prefix is missing from terraform/infra/terraform.tfvars"
if command -v gh > /dev/null && gh auth status > /dev/null 2>&1; then
  repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner)
  oidc_sub=$(gh api "repos/$repo/actions/oidc/customization/sub")
  if [ "$(jq -r .use_default <<< "$oidc_sub")" != "true" ]; then
    warn "$repo uses a custom OIDC sub template: check github_oidc_subject_prefix by hand"
  else
    expected=$(jq -r --arg r "$repo" '.sub_claim_prefix // ("repo:" + $r)' <<< "$oidc_sub")
    [ "$oidc_prefix" = "$expected" ] \
      || fail "github_oidc_subject_prefix is \"$oidc_prefix\", but $repo sends \"$expected\": the CI roles would refuse every token"
    info "GitHub OIDC subject: $oidc_prefix"
  fi
else
  info "gh is not available: github_oidc_subject_prefix is not compared with GitHub"
fi

# The app root's settings that must agree with the other roots. Checked now, not after a 20-minute infra apply.
# A project adds its own checks here (for example: an internal Gateway for a CloudFront VPC origin, GitOps on when
# Argo CD deploys the app).
if [ "$with_app" = true ] && grep -Eq '^[[:space:]]*github_oidc_subject_prefix[[:space:]]*=' "$APP/terraform.tfvars"; then
  # A role of the app root that GitHub assumes (e.g. a frontend deploy) trusts the same subject as infra's CI roles
  [ "$(tfvar "$APP/terraform.tfvars" github_oidc_subject_prefix)" = "$oidc_prefix" ] \
    || fail "github_oidc_subject_prefix differs in terraform/app and terraform/infra: the app's role would refuse GitHub's tokens"
fi

# Elastic IPs: one per NAT gateway, and the quota (5 per region by default) is shared by the whole AWS account.
# Ours (tag Project) do not count: on a re-run they already exist.
nat_count=$(tfvar_raw "$INFRA/terraform.tfvars" az_count)
[ "$(tfvar_raw "$INFRA/terraform.tfvars" single_nat_gateway)" = "true" ] && nat_count=1
eip_used=$(aws ec2 describe-addresses --region "$region" --query 'length(Addresses)' --output text)
eip_ours=$(aws ec2 describe-addresses --region "$region" --filters "Name=tag:Project,Values=$project" \
  --query 'length(Addresses)' --output text)
eip_quota=$(aws service-quotas get-service-quota --region "$region" --service-code ec2 --quota-code L-0263D0A3 \
  --query 'Quota.Value' --output text 2> /dev/null || echo 5)
eip_free=$(( ${eip_quota%.*} - eip_used + eip_ours ))
[ "$eip_free" -ge "$nat_count" ] \
  || fail "only $eip_free Elastic IP(s) free in $region (quota ${eip_quota%.*}, used $eip_used), the NAT gateways need $nat_count"
info "Elastic IPs: $nat_count needed, $eip_free free in $region"

# Spot nodes need the account-wide service-linked role AWSServiceRoleForEC2Spot before the first spot launch.
# Karpenter's policy may not create it (by design): without it every node silently falls back to on-demand
# (live test 2). One-time and free; teardown.sh does not delete it.
if [ "$(tfvar_raw "$PLATFORM/terraform.tfvars" enable_karpenter)" = "true" ] \
  && grep -E '^[[:space:]]*capacity_types[[:space:]]*=' "$PLATFORM/terraform.tfvars" | grep -q '"spot"'; then
  if aws iam get-role --role-name AWSServiceRoleForEC2Spot > /dev/null 2>&1; then
    info "EC2 Spot service-linked role: exists"
  elif confirm "The EC2 Spot service-linked role is missing: Karpenter could launch on-demand nodes only. Create it now (one-time, account-wide, free)?"; then
    aws iam create-service-linked-role --aws-service-name spot.amazonaws.com > /dev/null
    info "EC2 Spot service-linked role: created"
  else
    warn "no EC2 Spot service-linked role: Karpenter launches on-demand nodes only (more expensive)"
  fi
fi

# CI plans with an uploaded COPY of the infra tfvars: warn if the local file changed since then
check_ci_tfvars_copy

log "Cost (scripts/cost-estimate.sh: from the switches in the tfvars, prices of live test 2)"
# With an app root: one more Karpenter node for the app's pods (a guess: change --app-nodes to your app's size)
if [ "$with_app" = true ]; then
  "$SCRIPT_DIR/cost-estimate.sh" --app-nodes 1
else
  "$SCRIPT_DIR/cost-estimate.sh"
fi
if cost_guardian_installed; then
  info "cost guardian: installed (it mails you if the environment is left running)"
else
  warn "the cost guardian is not installed: nothing warns you if you forget the teardown (./scripts/cost-guardian.sh apply)"
fi
warn "this creates billed AWS resources. When you are done: ./scripts/teardown.sh"
confirm "Build the whole environment now?" || exit 0

# ---------- 1. bootstrap: the state bucket (local state) ----------
tf bootstrap init -input=false
tf_apply bootstrap
bucket=$(tf bootstrap output -raw state_bucket_name)

# ---------- Switch infra and platform to the remote state ----------
remote_roots=(infra platform)
[ "$with_app" = true ] && remote_roots+=(app)
log "Remote state for ${remote_roots[*]} (bucket from the bootstrap output)"
for root in "${remote_roots[@]}"; do
  dir="$TF_DIR/$root"
  if [ -f "$dir/backend_override.tf" ]; then
    # Local mode is for plans only. If something was APPLIED in it, deleting the override would lose
    # that state and leave the resources orphaned in AWS: stop instead.
    if [ -f "$dir/terraform.tfstate" ] && [ "$(jq '.resources | length' "$dir/terraform.tfstate")" -gt 0 ]; then
      fail "$dir/terraform.tfstate has resources: something was applied in local mode. Destroy it there first."
    fi
    rm -f "$dir/backend_override.tf" "$dir/terraform.tfstate" "$dir/terraform.tfstate.backup"
    info "$root: local backend override removed"
  fi

  # backend.hcl is derived data (git-ignored): written here, not copied by hand
  cat > "$dir/backend.hcl" << EOF2
# Generated by scripts/apply-all.sh from the outputs of terraform/bootstrap (git-ignored).
bucket = "$bucket"
region = "$region"
EOF2
  tf "$root" init -input=false -reconfigure -backend-config=backend.hcl
done

# ---------- 2. infra: VPC, EKS, node group, access entries, add-ons, ECR, CI roles (~20 minutes) ----------
tf_apply infra
cluster=$(tf infra output -raw cluster_name)
info "elapsed: $(elapsed)"

platform_cluster=$(tfvar "$PLATFORM/terraform.tfvars" cluster_name)
[ "$platform_cluster" = "$cluster" ] \
  || fail "cluster_name in terraform/platform/terraform.tfvars ($platform_cluster) differs from the infra output ($cluster)"

log "kubectl for $cluster"
aws eks update-kubeconfig --name "$cluster" --region "$region" --alias "$cluster"
kubectl wait --for=condition=Ready nodes --all --timeout=10m

# ---------- 3. GitHub Actions (optional): the CI roles exist only now ----------
if command -v gh > /dev/null && confirm "Connect GitHub Actions now (scripts/github-ci-secrets.sh)?"; then
  "$SCRIPT_DIR/github-ci-secrets.sh"
fi

# ---------- 4. platform: LB controller, Karpenter, Envoy Gateway, gp3 ----------
tf_apply platform

log "Waiting for the platform components"
kubectl -n kube-system rollout status deployment/aws-load-balancer-controller --timeout=5m
if [ "$(tfvar_raw "$PLATFORM/terraform.tfvars" enable_karpenter)" = "true" ]; then
  kubectl -n kube-system rollout status deployment/karpenter --timeout=5m
fi
kubectl -n envoy-gateway-system rollout status deployment/envoy-gateway --timeout=5m

gateway=$(kubectl -n gateway get gateway -o jsonpath='{.items[0].metadata.name}')
kubectl -n gateway wait "gateway/$gateway" --for=condition=Programmed --timeout=10m
address=$(kubectl -n gateway get gateway "$gateway" -o jsonpath='{.status.addresses[0].value}')

# ---------- 5. app: the project's own AWS parts (only with terraform/app/terraform.tfvars) ----------
# After the platform, because an app root usually READS what the platform made (the cluster, the Gateway's NLB).
# With GitOps, Argo CD is already running: app manifests that need this root (an ExternalSecret needs its secret)
# fail their first sync and succeed on a later one (the ApplicationSet retries).
if [ "$with_app" = true ]; then
  app_cluster=$(tfvar "$APP/terraform.tfvars" cluster_name)
  [ -z "$app_cluster" ] || [ "$app_cluster" = "$cluster" ] \
    || fail "cluster_name in terraform/app/terraform.tfvars ($app_cluster) differs from the infra output ($cluster)"
  tf_apply app
  info "elapsed: $(elapsed)"

  # External Secrets waits longer after every failure (128 s, 256 s, ...). A secret that got its value only now
  # (this root) would be read again many minutes later, and Argo CD's sync waits for it (Timeledger's live test: it
  # passed at the 9th retry). Ask every ExternalSecret to read again now.
  if kubectl get crd externalsecrets.external-secrets.io > /dev/null 2>&1; then
    log "External Secrets: every ExternalSecret reads its secret again now (force-sync)"
    kubectl get externalsecrets --all-namespaces -o jsonpath='{range .items[*]}{.metadata.namespace} {.metadata.name}{"\n"}{end}' |
      while read -r es_ns es_name; do
        [ -n "$es_name" ] || continue
        kubectl -n "$es_ns" annotate externalsecret "$es_name" force-sync="$(date +%s)" --overwrite > /dev/null
        info "$es_ns/$es_name"
      done
  fi

  # A role or a value the CI needs may come from this root's outputs: github-ci-secrets.sh can run again.
  if command -v gh > /dev/null && confirm "Run scripts/github-ci-secrets.sh again (the app root's values, if your project sets any)?"; then
    "$SCRIPT_DIR/github-ci-secrets.sh"
  fi
fi

# ---------- 6. Summary ----------
log "Done in $(elapsed)"
kubectl get nodes -o wide
echo
echo "Pods that are not Running / Completed (should be empty):"
kubectl get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded
echo
if [ "$(gateway_scheme "$gateway")" = "internal" ]; then
  # An internal NLB has private addresses only: it answers only inside the VPC (the smoke test calls it from a pod)
  info "Gateway '$gateway': http://$address  (internal: reachable only inside the VPC)"
else
  info "Gateway '$gateway': http://$address  (DNS of a new NLB can take a few minutes)"
fi
# The optional stacks have no public endpoint: how to reach them (the commands are Terraform outputs)
if [ "$(tfvar_raw "$PLATFORM/terraform.tfvars" enable_observability)" = "true" ]; then
  info "Grafana: $(tf platform output -raw grafana_port_forward)   (user admin, password: terraform -chdir=terraform/platform output -raw grafana_admin_password)"
fi
if [ "$(tfvar_raw "$PLATFORM/terraform.tfvars" enable_gitops)" = "true" ]; then
  info "Argo CD: $(tf platform output -raw argocd_port_forward)   (user admin, password: $(tf platform output -raw argocd_admin_password_command))"
fi
if [ "$with_app" = true ]; then
  info "The app root's outputs:"
  tf app output | sed 's/^/      /'
fi
info "Next: ./scripts/smoke-test.sh, and at the end ./scripts/teardown.sh"
