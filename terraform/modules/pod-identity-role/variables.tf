# Inputs of the pod-identity-role module.
# No defaults, except optional() object attributes whose default is the neutral
# "nothing extra" value (empty map or set). Every caller passes every input.

variable "name" {
  description = "Name of the IAM role. Also the prefix of the customer managed policy names."
  type        = string

  validation {
    # IAM role names: max 64 characters
    condition     = length(var.name) > 0 && length(var.name) <= 64
    error_message = "name must be 1-64 characters (IAM role name limit)."
  }
}

variable "permissions" {
  description = <<-EOT
    What the role may do. At least one of the two must be non-empty.
    policies: customer managed policies to create and attach (short static name => policy JSON).
    managed_policy_arns: existing policies to attach (e.g. AWS managed policies for EKS add-ons).
  EOT
  type = object({
    # map, not list: for_each keys must be known at plan time,
    # and a stable key does not shift the others when one is removed (md 15.2)
    policies = optional(map(string), {})
    # set: each policy can be attached once; usable directly in for_each
    managed_policy_arns = optional(set(string), [])
  })

  validation {
    # a role without any permission is a mistake
    condition     = length(var.permissions.policies) + length(var.permissions.managed_policy_arns) > 0
    error_message = "permissions must contain at least one policy or managed_policy_arn."
  }

  validation {
    condition     = alltrue([for arn in var.permissions.managed_policy_arns : startswith(arn, "arn:aws:iam::")])
    error_message = "managed_policy_arns must contain IAM policy ARNs (arn:aws:iam::...)."
  }
}

variable "association" {
  description = "Pod Identity association for the role. null: no association (e.g. an EKS add-on links the role itself)."
  type = object({
    cluster_name    = string
    namespace       = string
    service_account = string
  })
  nullable = true # the default too, written out to show null is intended

  validation {
    # the conditional evaluates only one branch, so values(null) is never called
    condition = var.association == null ? true : alltrue([
      for v in values(var.association) : length(v) > 0
    ])
    error_message = "association fields must not be empty strings."
  }
}