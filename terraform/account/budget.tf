# ==========================================================================================
# 1. Budget: e-mails when the month's cost of the project reaches the limit.
# What "the project" is depends on var.cost_scope (main.tf): the Project tag in an own account, the region in
# a member account of an Organization (it cannot activate cost allocation tags).
# Budgets work on billing data: they react hours later, not minutes. The leftover check is the fast one.
# ==========================================================================================

locals {
  # TagKeyValue: "user:" = a tag WE set (not one AWS generates), "$" separates the key and the value.
  # $$ is a literal $ in Terraform (a single $ would start a ${...} reference).
  budget_filter = local.use_tags ? {
    name   = "TagKeyValue"
    values = ["user:Project$${var.project_name}"]
    } : {
    name   = "Region"
    values = [var.region]
  }

  # threshold (% of the limit) => ACTUAL (spent) or FORECASTED (where the month will end)
  budget_alerts = {
    "actual-50"      = { percent = 50, type = "ACTUAL" }
    "actual-80"      = { percent = 80, type = "ACTUAL" }
    "actual-100"     = { percent = 100, type = "ACTUAL" }
    "forecasted-100" = { percent = 100, type = "FORECASTED" }
  }
}

resource "aws_budgets_budget" "monthly" {
  count = var.enable_budget ? 1 : 0

  name         = "${local.name}-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd) # the Budgets API wants the amount as text
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name   = local.budget_filter.name
    values = local.budget_filter.values
  }

  dynamic "notification" {
    for_each = local.budget_alerts

    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value.percent
      threshold_type             = "PERCENTAGE"
      notification_type          = notification.value.type
      subscriber_email_addresses = [var.notification_email] # directly, no SNS topic (no confirmation needed)
    }
  }

  depends_on = [aws_ce_cost_allocation_tag.this] # "tag": the filter works only on an activated tag
}
