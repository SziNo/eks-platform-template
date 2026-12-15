# ---------- The project (the same values as in the other three roots) ----------
variable "project_name" {
  description = "Short project name, the same as in the other roots: prefix of the names here, and the Project tag the leftover check looks for."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,18}[a-z0-9]$", var.project_name))
    error_message = "project_name must be 3-20 chars: lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "owner" {
  description = "A short handle (not an e-mail), the same as in the other roots: the Owner tag the leftover check looks for."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,31}$", var.owner))
    error_message = "owner must be 2-32 chars: lowercase letters, digits and hyphens, starting with a letter (a short handle, not an e-mail)."
  }
}

variable "region" {
  description = "The project's region: the Lambda functions run and check there; with cost_scope = \"region\" the costs are filtered on it."
  type        = string

  validation {
    condition     = can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]$", var.region))
    error_message = "region must look like an AWS region, e.g. eu-west-1."
  }
}

# ---------- Own account or shared account: how the costs of the project are found ----------
variable "cost_scope" {
  description = "How the budget, the anomaly monitor and the AI summary find the project's costs. \"tag\": by the Project tag (an own account, or the management account of an Organization: only these can activate cost allocation tags). \"region\": by the region (a member account of an Organization, e.g. a shared learning or work account; the region must be used by nobody else)."
  type        = string

  validation {
    condition     = contains(["tag", "region"], var.cost_scope)
    error_message = "cost_scope must be \"tag\" or \"region\"."
  }
}

variable "notification_email" {
  description = "Where every alert goes. The SNS subscription has to be confirmed ONCE from the e-mail AWS sends after the first apply."
  type        = string
  sensitive   = true # personal data: kept out of the plan output

  validation {
    condition     = can(regex("^[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+$", var.notification_email))
    error_message = "notification_email must be an e-mail address."
  }
}

# ---------- 1. Budget ----------
variable "enable_budget" {
  description = "A monthly cost budget for the project's region, with e-mails at 50, 80 and 100 % (actual) and 100 % (forecast)."
  type        = bool
}

variable "monthly_budget_usd" {
  description = "The monthly limit of the budget, in USD."
  type        = number

  validation {
    condition     = var.monthly_budget_usd > 0
    error_message = "monthly_budget_usd must be more than 0."
  }
}

# ---------- 2. Anomaly detection ----------
variable "enable_anomaly_monitor" {
  description = "Cost Anomaly Detection. cost_scope = \"tag\": a monitor of the project's costs only. cost_scope = \"region\": a monitor of every AWS service of the whole ACCOUNT (it cannot filter on a region, and an account can have only one): leave it false in a shared account."
  type        = bool
}

variable "anomaly_threshold_usd" {
  description = "Report an anomaly only if its total impact is at least this many USD."
  type        = number

  validation {
    condition     = var.anomaly_threshold_usd >= 0
    error_message = "anomaly_threshold_usd cannot be negative."
  }
}

# ---------- 3. Leftover check ----------
variable "enable_leftover_check" {
  description = "Every hour: an e-mail if a cluster of the project runs longer than leftover_max_hours, or if billed resources are left without a cluster."
  type        = bool
}

variable "leftover_max_hours" {
  description = "After how many hours a running cluster counts as forgotten."
  type        = number

  validation {
    condition     = var.leftover_max_hours >= 1
    error_message = "leftover_max_hours must be at least 1."
  }
}

# ---------- 4. AI summary ----------
variable "enable_cost_ai_summary" {
  description = "Every Monday: the costs of the last two weeks (by the Project tag or the region: cost_scope), by service, summarized by a model on Amazon Bedrock."
  type        = bool
}

variable "bedrock_model_id" {
  description = "A Bedrock model or inference profile ID that THIS account may call (listed is not the same as callable: test it, see the .example)."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9.:-]+$", var.bedrock_model_id))
    error_message = "bedrock_model_id must look like a Bedrock model ID, e.g. eu.anthropic.claude-haiku-4-5-20251001-v1:0."
  }
}

variable "ai_summary_language" {
  description = "The language of the AI summary, e.g. English or Hungarian."
  type        = string
}
