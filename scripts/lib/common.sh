# shellcheck shell=bash
# ==========================================================================================
# Shared helpers for scripts/*.sh. Not run on its own: every script loads it with
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# Loading it also turns on strict mode in the calling script.
# ==========================================================================================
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