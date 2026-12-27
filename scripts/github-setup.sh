#!/usr/bin/env bash
# ==========================================================================================
# GitHub repository settings for a repo created from this template.
# Settings are NOT copied from a template, so run this once in every new repo.
# Idempotent: safe to run again any time (creates what is missing, updates what exists).
# Needs: gh (logged in, admin on the repo), jq. No AWS access needed.
#
# Usage (from anywhere inside the repo):
#   ./scripts/github-setup.sh                 # the repo of the current folder
#   ./scripts/github-setup.sh <owner>/<repo>  # another repo
#
# The CI secrets (role ARNs, tfvars, state bucket) come later, after the first infra apply:
# scripts/github-ci-secrets.sh.
# ==========================================================================================
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh" # log, warn, fail, require_*, tfvar; strict mode

# ---------- Settings ----------
RULESET_NAME="protect-main"
ENVIRONMENT="production"   # the gha-apply role trusts sub = repo:<owner>/<repo>:environment:production
ACTIONS_APP_ID=15368       # the GitHub Actions app: required checks must come from it (not from any status API call)
REQUIRED_CHECKS=(terraform-checks helm-charts workflow-lint terraform-plan) # job names in terraform-pr.yml

# ---------- Preconditions ----------
require_tools gh jq git
require_gh

REPO="${1:-$(gh repo view --json nameWithOwner --jq .nameWithOwner)}"
[ "$(gh api "repos/$REPO" --jq .permissions.admin)" = "true" ] || fail "you need admin rights on $REPO"
echo "Repository: $REPO"

# ---------- 1. Security features ----------
log "Secret scanning + push protection, Dependabot alerts + security updates"
gh api -X PATCH "repos/$REPO" --silent \
  -f 'security_and_analysis[secret_scanning][status]=enabled' \
  -f 'security_and_analysis[secret_scanning_push_protection][status]=enabled'
gh api -X PUT "repos/$REPO/vulnerability-alerts" --silent
gh api -X PUT "repos/$REPO/automated-security-fixes" --silent

# ---------- 2. Actions ----------
log "GITHUB_TOKEN read-only by default, workflows cannot approve pull requests"
gh api -X PUT "repos/$REPO/actions/permissions/workflow" --silent \
  -f default_workflow_permissions=read \
  -F can_approve_pull_request_reviews=false

log "Fork pull requests: approval needed for every external contributor"
if ! gh api -X PUT "repos/$REPO/actions/permissions/fork-pr-contributor-approval" --silent \
     -f approval_policy=all_external_contributors 2> /dev/null; then
  warn "could not set it through the API. In the browser: Settings -> Actions -> General ->"
  warn "Approval for running fork pull request workflows -> Require approval for all external contributors"
fi

log "Merging: squash only, auto-merge allowed, the branch deleted after the merge"
# Auto-merge: a pull request merges itself once the required checks are green (a GitOps project's deploy bot opens
# its tag bump with auto-merge on). The ruleset still decides WHEN: auto-merge only waits for it, it skips no check.
gh api -X PATCH "repos/$REPO" --silent \
  -F allow_squash_merge=true -F allow_merge_commit=false -F allow_rebase_merge=false \
  -F allow_auto_merge=true -F delete_branch_on_merge=true

# ---------- 3. Ruleset on the default branch ----------
log "Ruleset '$RULESET_NAME': no deletion, no force push, pull request + required checks, branch up to date"
checks_json=$(printf '%s\n' "${REQUIRED_CHECKS[@]}" \
  | jq -R --argjson app "$ACTIONS_APP_ID" '{context: ., integration_id: $app}' | jq -s .)

ruleset_json=$(jq -n --arg name "$RULESET_NAME" --argjson checks "$checks_json" '{
  name: $name,
  target: "branch",
  enforcement: "active",
  conditions: { ref_name: { include: ["~DEFAULT_BRANCH"], exclude: [] } },
  rules: [
    { type: "deletion" },
    { type: "non_fast_forward" },
    { type: "pull_request",
      parameters: {
        required_approving_review_count: 0,     # a solo repo: you cannot approve your own pull request
        dismiss_stale_reviews_on_push: false,
        require_code_owner_review: false,
        require_last_push_approval: false,
        required_review_thread_resolution: false,
        allowed_merge_methods: ["squash"]       # one clean commit per pull request on main
      } },
    { type: "required_status_checks",
      parameters: {
        strict_required_status_checks_policy: true, # the branch must be up to date with main
        do_not_enforce_on_create: false,
        required_status_checks: $checks          # a SKIPPED job counts as success (e.g. terraform-plan)
      } }
  ]
}')

ruleset_id=$(gh api "repos/$REPO/rulesets" | jq -r --arg name "$RULESET_NAME" '.[] | select(.name == $name) | .id')
if [ -n "$ruleset_id" ]; then
  gh api -X PUT "repos/$REPO/rulesets/$ruleset_id" --input - --silent <<< "$ruleset_json"
  echo "updated (id $ruleset_id)"
else
  gh api -X POST "repos/$REPO/rulesets" --input - --silent <<< "$ruleset_json"
  echo "created"
fi

# ---------- 4. The production environment ----------
log "Environment '$ENVIRONMENT': required reviewer (you), no admin bypass, only main may deploy"
my_id=$(gh api user --jq .id)
env_json=$(jq -n --argjson id "$my_id" '{
  reviewers: [ { type: "User", id: $id } ],
  prevent_self_review: false,      # solo repo: you approve the apply of your own merge
  can_admins_bypass: false,        # the rule applies to the repo admin too
  deployment_branch_policy: { protected_branches: false, custom_branch_policies: true }
}')
gh api -X PUT "repos/$REPO/environments/$ENVIRONMENT" --input - --silent <<< "$env_json"

has_main=$(gh api "repos/$REPO/environments/$ENVIRONMENT/deployment-branch-policies" \
  --jq '[.branch_policies[] | select(.name == "main" and .type == "branch")] | length')
if [ "$has_main" -eq 0 ]; then
  gh api -X POST "repos/$REPO/environments/$ENVIRONMENT/deployment-branch-policies" --silent \
    -f name=main -f type=branch
  echo "branch policy 'main' added"
else
  echo "branch policy 'main' already there"
fi

# ---------- 5. Non-sensitive repository variables (from terraform/infra/terraform.tfvars) ----------
log "Repository variables AWS_REGION and PROJECT_NAME"
tfvars="$TF_DIR/infra/terraform.tfvars"
if [ -f "$tfvars" ]; then
  region=$(tfvar "$tfvars" region)
  project=$(tfvar "$tfvars" project_name)
  if [ -z "$region" ] || [ -z "$project" ]; then fail "region or project_name not found in $tfvars"; fi
  gh variable set AWS_REGION --repo "$REPO" --body "$region"
  gh variable set PROJECT_NAME --repo "$REPO" --body "$project"
else
  warn "$tfvars not found: skipped. Create it from terraform.tfvars.example and run this script again."
fi

# ---------- Result ----------
log "Result"
echo "Security:"
gh api "repos/$REPO" --jq '.security_and_analysis | {secret_scanning: .secret_scanning.status, push_protection: .secret_scanning_push_protection.status}'
echo "Actions token:"
gh api "repos/$REPO/actions/permissions/workflow"
echo "Merging:"
gh api "repos/$REPO" --jq '{allow_squash_merge, allow_merge_commit, allow_rebase_merge, allow_auto_merge, delete_branch_on_merge}'
echo "Ruleset rules:"
gh api "repos/$REPO/rulesets" | jq -r --arg name "$RULESET_NAME" '.[] | select(.name == $name) | .id' \
  | xargs -I{} gh api "repos/$REPO/rulesets/{}" --jq '[.rules[].type]'
echo "Environment $ENVIRONMENT:"
gh api "repos/$REPO/environments/$ENVIRONMENT" --jq '{
  reviewers: [.protection_rules[] | select(.type == "required_reviewers") | .reviewers[].reviewer.login],
  can_admins_bypass, deployment_branch_policy }'
gh api "repos/$REPO/environments/$ENVIRONMENT/deployment-branch-policies" --jq '[.branch_policies[].name]'
echo "Variables:"
gh variable list --repo "$REPO"