#!/usr/bin/env bash
# ==========================================================================================
# The cost guardian (terraform/account/): a safety net for the money, separate from the environment.
# Set up once, it stays: apply-all.sh and teardown.sh do not touch it (it has to warn exactly when the
# environment is, or should be, gone). Its state is LOCAL (terraform/account/terraform.tfstate, git-ignored):
# the state bucket of the other roots is deleted by every teardown.
#
# Usage:  ./scripts/cost-guardian.sh plan       # what would change
#         ./scripts/cost-guardian.sh apply      # plan -> y/N -> apply; then confirm the subscription e-mail
#         ./scripts/cost-guardian.sh test       # run the Lambda functions now: they send a mail even if all is well
#         ./scripts/cost-guardian.sh destroy    # remove it (type the project name)
# ==========================================================================================
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

ACCOUNT_DIR="$TF_DIR/account"
TFVARS="$ACCOUNT_DIR/terraform.tfvars"

require_tools terraform aws jq
[ -f "$TFVARS" ] || fail "no $TFVARS: cp terraform/account/terraform.tfvars.example terraform/account/terraform.tfvars, then fill it in"
require_aws

project=$(tfvar "$TFVARS" project_name)
region=$(tfvar "$TFVARS" region)

# The same project and region as the environment (if its tfvars is there): the leftover check looks for its tags
infra_tfvars="$TF_DIR/infra/terraform.tfvars"
if [ -f "$infra_tfvars" ]; then
  for key in project_name owner region; do
    [ "$(tfvar "$TFVARS" "$key")" = "$(tfvar "$infra_tfvars" "$key")" ] \
      || fail "$key differs in terraform/account and terraform/infra: the cost guardian would watch another project"
  done
fi

init() { tf account init -input=false > /dev/null; }

case "${1:-}" in
  plan)
    init
    tf account plan -input=false
    ;;
  apply)
    log "Cost guardian of '$project' in $region"
    init
    tf_apply account
    log "Done"
    if [ "$(tf account output -json lambda_functions | jq 'length')" -gt 0 ]; then
      info "AWS sends a mail to the notification address: click 'Confirm subscription' once,"
      info "otherwise the alerts of the Lambda functions do not arrive. Check it with:"
      info "  aws sns list-subscriptions-by-topic --region $region --topic-arn \$(terraform -chdir=terraform/account output -raw sns_topic_arn)"
      info "Then: ./scripts/cost-guardian.sh test"
    fi
    ;;
  test)
    functions=$(tf account output -json lambda_functions)
    [ "$(jq 'length' <<< "$functions")" -gt 0 ] || fail "no Lambda function is on (enable_leftover_check, enable_cost_ai_summary)"
    for name in $(jq -r '.[]' <<< "$functions"); do
      log "Running $name (it sends a mail)"
      aws lambda invoke --region "$region" --function-name "$name" \
        --cli-binary-format raw-in-base64-out --payload '{"test": true}' /dev/stdout | jq -c . || true
    done
    info "Mails can take a minute. Logs: aws logs tail /aws/lambda/<name> --region $region --since 10m"
    ;;
  destroy)
    log "Removing the cost guardian of '$project' in $region"
    read -r -p "Type the project name to confirm: " answer
    [ "$answer" = "$project" ] || fail "not confirmed: nothing was removed"
    init
    tf account destroy -input=false -auto-approve
    ;;
  *)
    fail "usage: $0 plan | apply | test | destroy"
    ;;
esac
