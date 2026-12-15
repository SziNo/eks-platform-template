variable "name" {
  description = "Name of the function (also of its role, log group and schedule)."
  type        = string
}

variable "description" {
  description = "One line about what it does."
  type        = string
}

variable "source_file" {
  description = "The Python file of the function (one file, standard library + boto3 only)."
  type        = string
}

variable "handler" {
  description = "<file name without .py>.<function>, e.g. leftover_check.handler."
  type        = string
}

variable "policy_json" {
  description = "What the function may do (the permission policy of its role). The log writing rights are added here."
  type        = string
}

variable "environment" {
  description = "Environment variables of the function."
  type        = map(string)
}

variable "schedule_expression" {
  description = "When it runs: rate(1 hour), or cron(min hour day-of-month month day-of-week year) in UTC."
  type        = string
}

variable "timeout" {
  description = "Seconds before Lambda stops the function."
  type        = number
}
