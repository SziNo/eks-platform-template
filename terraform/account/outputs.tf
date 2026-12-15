output "sns_topic_arn" {
  description = "The alert topic of the Lambda functions (null if both are off)."
  value       = local.need_topic ? aws_sns_topic.alerts[0].arn : null
}

output "lambda_functions" {
  description = "The Lambda functions that are on: scripts/cost-guardian.sh test invokes them."
  value = merge(
    var.enable_leftover_check ? { leftover_check = module.leftover_check[0].function_name } : {},
    var.enable_cost_ai_summary ? { ai_summary = module.ai_summary[0].function_name } : {},
  )
}

output "budget_name" {
  description = "The budget (null if off)."
  value       = var.enable_budget ? aws_budgets_budget.monthly[0].name : null
}
