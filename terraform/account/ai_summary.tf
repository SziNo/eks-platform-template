# ==========================================================================================
# 4. AI summary: every Monday a Lambda function reads the costs of the last two weeks (by the Project tag or
# the region: var.cost_scope, main.tf), by service, from Cost Explorer, asks a model on Amazon Bedrock for a
# short summary, and mails both.
# The numbers come from Cost Explorer, the model only writes the text: the prompt forbids new numbers,
# and the mail contains the real table too. Cost: 1 Cost Explorer request (0.01 USD) and a few cents of
# model use per week.
#
# IAM for an inference profile (an ID like "eu.anthropic..."): the profile can send the request to any
# region of its geography, so the role needs bedrock:InvokeModel on the PROFILE and on the MODEL behind it,
# in those regions. Only this one model: not bedrock:* on "*".
# ==========================================================================================

locals {
  # "eu.anthropic.claude-haiku-4-5-20251001-v1:0" -> "anthropic.claude-haiku-4-5-20251001-v1:0"
  bedrock_base_model = replace(var.bedrock_model_id, "/^(eu|us|apac|global)\\./", "")
  bedrock_is_profile = local.bedrock_base_model != var.bedrock_model_id
}

data "aws_iam_policy_document" "ai_summary" {
  count = var.enable_cost_ai_summary ? 1 : 0

  statement {
    sid       = "ReadCosts"
    actions   = ["ce:GetCostAndUsage"] # Cost Explorer has no resource-level permissions
    resources = ["*"]
  }

  statement {
    sid     = "InvokeOneModel"
    actions = ["bedrock:InvokeModel"] # the Converse API is authorized as InvokeModel
    resources = concat(
      local.bedrock_is_profile ? ["arn:aws:bedrock:${var.region}:${data.aws_caller_identity.current.account_id}:inference-profile/${var.bedrock_model_id}"] : [],
      ["arn:aws:bedrock:*::foundation-model/${local.bedrock_base_model}"], # * = the regions the profile may route to
    )
  }

  statement {
    sid       = "SendSummary"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts[0].arn]
  }
}

module "ai_summary" {
  source = "./modules/scheduled-lambda"
  count  = var.enable_cost_ai_summary ? 1 : 0

  name        = "${local.name}-ai-summary"
  description = "Weekly: the costs of ${var.project_name}'s region, summarized by a Bedrock model (cost guardian)"
  source_file = "${path.module}/lambda/cost_summary.py"
  handler     = "cost_summary.handler"
  policy_json = data.aws_iam_policy_document.ai_summary[0].json
  timeout     = 120 # the model's answer can take a few seconds

  schedule_expression = "cron(0 7 ? * MON *)" # Mondays 07:00 UTC

  environment = {
    PROJECT    = var.project_name
    COST_SCOPE = var.cost_scope # "tag": filter on the Project tag; "region": on the region
    MODEL_ID   = var.bedrock_model_id
    LANGUAGE   = var.ai_summary_language
    TOPIC_ARN  = aws_sns_topic.alerts[0].arn
  }

  depends_on = [aws_ce_cost_allocation_tag.this]
}
