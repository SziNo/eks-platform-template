variable "project_name" {
  description = "Short project name, used as a prefix in resource names (e.g. the state bucket name)."
  type        = string

  validation {
    # It goes into an S3 bucket name: lowercase letters, digits, hyphens; max 20 chars,
    # so "<project>-tfstate-<account_id>-<region>" stays under the 63-char S3 limit.
    condition     = can(regex("^[a-z][a-z0-9-]{1,18}[a-z0-9]$", var.project_name))
    error_message = "project_name must be 3-20 chars: lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "owner" {
  description = "Who owns these resources: a short handle (not an e-mail). The Owner tag on every resource, next to Project; in a shared AWS account it tells whose they are."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,31}$", var.owner))
    error_message = "owner must be 2-32 chars: lowercase letters, digits and hyphens, starting with a letter (a short handle, not an e-mail)."
  }
}

variable "region" {
  description = "AWS region for the state bucket (and for the whole project)."
  type        = string

  validation {
    condition     = can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]$", var.region))
    error_message = "region must look like an AWS region, e.g. eu-west-1."
  }
}