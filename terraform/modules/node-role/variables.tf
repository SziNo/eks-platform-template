# Inputs of the node-role module.
# No defaults: every caller passes every input, even [] or null.

variable "name" {
  description = "Name of the IAM role of the nodes."
  type        = string

  validation {
    # IAM role names: max 64 characters
    condition     = length(var.name) > 0 && length(var.name) <= 64
    error_message = "name must be 1-64 characters (IAM role name limit)."
  }
}

variable "extra_policy_arns" {
  description = "Policies to attach on top of the base node policies (e.g. for a GPU or Windows node group). Usually []."
  type        = set(string) # each policy once; usable directly in for_each

  validation {
    condition     = alltrue([for arn in var.extra_policy_arns : startswith(arn, "arn:aws:iam::")])
    error_message = "extra_policy_arns must contain IAM policy ARNs (arn:aws:iam::...)."
  }

  validation {
    # The VPC CNI has its own Pod Identity role (md 9.6). On the node role, EVERY pod on the node
    # could use it through IMDS if the hop limit ever changed (md 8.4).
    condition     = !contains(var.extra_policy_arns, "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy")
    error_message = "AmazonEKS_CNI_Policy must not be on the node role: the VPC CNI has its own Pod Identity role (md 9.6)."
  }
}

variable "access_entry" {
  description = <<-EOT
    EC2_LINUX access entry for the nodes (md 8.3).
    null: no entry, e.g. for a managed node group (EKS creates its entry by itself).
    Needed for self-managed nodes, e.g. the ones Karpenter launches: without it they never become Ready.
  EOT
  type = object({
    cluster_name = string
  })
  nullable = true # the default too, written out to show null is intended

  validation {
    condition     = var.access_entry == null ? true : length(var.access_entry.cluster_name) > 0
    error_message = "access_entry.cluster_name must not be empty."
  }
}