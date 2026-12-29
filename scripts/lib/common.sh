# shellcheck shell=bash
# ==========================================================================================
# Shared helpers for scripts/*.sh. Not run on its own: every script loads it with
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# Loading it also turns on strict mode in the calling script.
# ==========================================================================================

# Scripts only, never your terminal: sourced there, strict mode would stay on in the shell, and the first failing
# command would close the whole terminal (it happened in the helpdesk project's live test). For one helper by hand,
# use a subshell: bash -c 'source scripts/lib/common.sh && tfvar_raw terraform/infra/terraform.tfvars az_count'
if [[ $- == *i* ]]; then
  printf 'scripts/lib/common.sh is for scripts, not an interactive shell. Use a subshell, e.g.\n' >&2
  printf "  bash -c 'source scripts/lib/common.sh && tfvar_raw terraform/infra/terraform.tfvars az_count'\n" >&2
  return 1
fi

set -euo pipefail # stop at the first error, unset variable or failing pipe: never half-done silently

REPO_ROOT=$(git rev-parse --show-toplevel)
TF_DIR="$REPO_ROOT/terraform"
SCRIPT_DIR="$REPO_ROOT/scripts"
export REPO_ROOT TF_DIR SCRIPT_DIR

# ---------- Output ----------
log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Time since the script started (bash counts SECONDS by itself)
SECONDS=0
elapsed() { printf '%dm%02ds' $((SECONDS / 60)) $((SECONDS % 60)); }

# ---------- Checks ----------
# require_tools terraform aws kubectl ...: stop if one is missing
require_tools() {
  local tool
  for tool in "$@"; do
    command -v "$tool" > /dev/null || fail "$tool is not installed"
  done
}
require_aws() { aws sts get-caller-identity > /dev/null 2>&1 || fail "the AWS CLI is not logged in (aws sts get-caller-identity failed)"; }
require_gh()  { gh auth status > /dev/null 2>&1 || fail "gh is not logged in: run gh auth login"; }

# confirm "Question?": 0 (true) only for y / yes, so a plain Enter means NO
confirm() {
  local answer
  read -r -p "$1 [y/N] " answer
  [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# ---------- tfvars ----------
# tfvar <file> <name>: the value of a top-level STRING variable:  region = "eu-west-1"  ->  eu-west-1
tfvar() {
  sed -nE "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*\"([^\"]*)\".*/\1/p" "$1" | head -n 1
}
# tfvar_raw <file> <name>: a value without quotes (bool, number):  enable_karpenter = true  ->  true
tfvar_raw() {
  sed -nE "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*([^#[:space:]]+).*/\1/p" "$1" | head -n 1
}

# ---------- Terraform ----------
# tf <root> <args...>: terraform in terraform/<root>, from anywhere
tf() { terraform -chdir="$TF_DIR/$1" "${@:2}"; }

# cost_guardian_installed: true if the cost guardian's LOCAL state has resources (cost-guardian.sh apply on this
# machine). It does not ask AWS: installed from another machine, or deleted in the console, it is wrong.
cost_guardian_installed() {
  jq -e '(.resources // []) | length > 0' "$TF_DIR/account/terraform.tfstate" > /dev/null 2>&1
}

# tf_apply <root>: plan to a file, show it, ask, then apply EXACTLY that plan (no auto-approve)
tf_apply() {
  local root=$1 code
  log "terraform plan: $root"
  set +e
  tf "$root" plan -input=false -detailed-exitcode -out=tfplan
  code=$?
  set -e
  case $code in
    0) info "$root: no changes"; rm -f "$TF_DIR/$root/tfplan"; return 0 ;;
    2) ;; # there are changes
    *) fail "terraform plan failed in $root" ;;
  esac
  confirm "Apply this plan to $root?" || fail "stopped by you: nothing was applied in $root"
  tf "$root" apply -input=false tfplan
  rm -f "$TF_DIR/$root/tfplan"
}

# ---------- The CI copy of the infra tfvars ----------
# github-ci-secrets.sh uploads terraform/infra/terraform.tfvars as the INFRA_TFVARS secret: a COPY.
# Next to it, it stores the file's SHA-256 in the INFRA_TFVARS_SHA256 repository variable (a secret can
# never be read back, a hash can be compared). The hash is not reversible: the file is long.
INFRA_TFVARS_FILE="$TF_DIR/infra/terraform.tfvars"

tfvars_hash() { sha256sum "$INFRA_TFVARS_FILE" | cut -d ' ' -f 1; }

# gh_repo: owner/name of this checkout's repository. Every gh call names it (--repo): without it, in a repository
# with two remotes (a project and its upstream template), gh may answer about the other one (the AIOps template's
# live test: leftovers.sh listed the upstream template's variables).
gh_repo() { gh repo view --json nameWithOwner --jq .nameWithOwner; }

# gh_variable <name>: a repository variable's value, empty if it is not set
gh_variable() { gh variable list --repo "$(gh_repo)" --json name,value --jq ".[] | select(.name == \"$1\") | .value"; }

# check_ci_tfvars_copy: if CI is connected, warn when its copy of the tfvars is older than the local file.
# Only a warning: updating the copy stays a deliberate step (./scripts/github-ci-secrets.sh).
check_ci_tfvars_copy() {
  if ! command -v gh > /dev/null || ! gh auth status > /dev/null 2>&1; then
    info "gh is not available: the CI copy of the tfvars is not checked"
    return 0
  fi
  if [ "$(gh_variable CI_AWS_ENABLED)" != "true" ]; then
    info "GitHub CI is not connected (CI_AWS_ENABLED is not true): nothing to compare"
    return 0
  fi
  if [ "$(gh_variable INFRA_TFVARS_SHA256)" = "$(tfvars_hash)" ]; then
    info "the CI copy of terraform/infra/terraform.tfvars is up to date"
  else
    warn "the CI copy of terraform/infra/terraform.tfvars is OUTDATED: CI plans with the old values."
    warn "Update it when you are ready: ./scripts/github-ci-secrets.sh"
  fi
}

# ---------- The Gateway's load balancer ----------
# gateway_scheme <gateway>: "internet-facing" or "internal", read from the annotation on the LoadBalancer Service
# that Envoy Gateway made for this Gateway (the platform's EnvoyProxy sets it from gateway.scheme in the tfvars).
# Asked from the cluster, not guessed from the DNS name: the cluster has the setting the NLB was made with.
gateway_scheme() {
  kubectl -n envoy-gateway-system get services -l "gateway.envoyproxy.io/owning-gateway-name=$1" \
    -o jsonpath='{.items[0].metadata.annotations.service\.beta\.kubernetes\.io/aws-load-balancer-scheme}'
}
