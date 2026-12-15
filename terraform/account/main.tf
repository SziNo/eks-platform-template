# ==========================================================================================
# Cost guardian (phase 7): a safety net for the money, separate from the environment.
# This root is NOT part of apply-all.sh / teardown.sh: it is set up once and stays, so it can warn
# exactly when the environment is (or should be) gone. Run it with scripts/cost-guardian.sh.
#
#   1. budget           monthly limit of the project's costs              AWS Budgets        budget.tf
#   2. anomaly monitor  unusual cost of the project (or of the account)   Cost Anomaly Det.  anomaly.tf
#   3. leftover check   hourly: a forgotten cluster, or leftovers         Lambda + Scheduler leftover.tf
#   4. AI summary       weekly: the costs, summarized by a model          Lambda + Bedrock   ai_summary.tf
#
# OWN ACCOUNT OR SHARED ACCOUNT: var.cost_scope is the one switch for 1, 2 and 4.
#   "tag"    the costs of the Project tag. Needs the tag ACTIVATED as a cost allocation tag (below), which only
#            an own account or the management account of an Organization can do.
#   "region" the costs of the region. For a member account of an Organization (a shared learning or work
#            account: "Linked account doesn't have access to cost allocation tags"); the region must be yours.
# The leftover check (3) does not depend on it: it reads the tags of the running resources directly, and
# plain resource tags need no activation.
# Every part has its own toggle as well: in a shared account some parts do not make sense.
# ==========================================================================================

data "aws_caller_identity" "current" {}

locals {
  name    = "${var.project_name}-cost-guardian"
  cluster = "${var.project_name}-eks" # the infra root names the cluster like this

  # Budget and anomaly mails go straight to the address (their own e-mail subscribers, no topic needed).
  # The Lambda functions publish to an SNS topic, so the topic exists only if one of them is on.
  need_topic = var.enable_leftover_check || var.enable_cost_ai_summary

  use_tags = var.cost_scope == "tag"
}

# ---------- cost_scope = "tag": the tags become usable in cost data (budget, anomaly monitor, Cost Explorer) ----------
# A tag can be activated only after it has appeared in the billing data: a resource has to carry it for up to
# a day first. On a brand-new account the first apply can fail with "tag keys not found": run an environment
# once (apply-all.sh), wait a day, then apply this root. Activation counts only from then on, not backwards.
resource "aws_ce_cost_allocation_tag" "this" {
  for_each = local.use_tags ? toset(["Project", "Owner"]) : toset([])

  tag_key = each.key
  status  = "Active"
}

# ---------- The alert channel of the Lambda functions ----------
resource "aws_sns_topic" "alerts" {
  count = local.need_topic ? 1 : 0

  name = local.name
}

resource "aws_sns_topic_subscription" "email" {
  count = local.need_topic ? 1 : 0

  topic_arn = aws_sns_topic.alerts[0].arn
  protocol  = "email"
  endpoint  = var.notification_email
  # Stays "PendingConfirmation" until you click the link in the e-mail AWS sends: Terraform cannot do that.
}
