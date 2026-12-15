# ==========================================================================================
# 2. Cost Anomaly Detection: machine learning on the cost history, a mail when costs are much higher than usual.
# A monitor can watch a tag, a cost category or an account, NOT a region. So var.cost_scope (main.tf) decides:
#   "tag"    a CUSTOM monitor of the Project tag: only the project's costs, fine in any account
#   "region" a DIMENSIONAL monitor of every AWS service of the WHOLE account. An account can have only one,
#            and it reports everyone's anomalies: in a shared account leave enable_anomaly_monitor = false.
# ==========================================================================================

resource "aws_ce_anomaly_monitor" "this" {
  count = var.enable_anomaly_monitor ? 1 : 0

  name         = "${local.name}-${local.use_tags ? "project" : "services"}"
  monitor_type = local.use_tags ? "CUSTOM" : "DIMENSIONAL"

  # DIMENSIONAL: by service, account-wide. CUSTOM: an expression, here the Project tag.
  monitor_dimension = local.use_tags ? null : "SERVICE"
  monitor_specification = local.use_tags ? jsonencode({
    Tags = { Key = "Project", Values = [var.project_name], MatchOptions = ["EQUALS"] }
  }) : null

  depends_on = [aws_ce_cost_allocation_tag.this] # "tag": the monitor needs an activated tag
}

resource "aws_ce_anomaly_subscription" "daily" {
  count = var.enable_anomaly_monitor ? 1 : 0

  name             = "${local.name}-daily"
  frequency        = "DAILY" # an e-mail subscriber gets a daily or weekly digest (IMMEDIATE needs SNS)
  monitor_arn_list = [aws_ce_anomaly_monitor.this[0].arn]

  subscriber {
    type    = "EMAIL"
    address = var.notification_email
  }

  # Only anomalies with at least this total impact in USD
  threshold_expression {
    dimension {
      key           = "ANOMALY_TOTAL_IMPACT_ABSOLUTE"
      match_options = ["GREATER_THAN_OR_EQUAL"]
      values        = [tostring(var.anomaly_threshold_usd)]
    }
  }
}
