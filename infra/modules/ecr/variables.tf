variable "name" {
  description = "Prefix of the repository names (the project name): <name>/<repository>."
  type        = string
}

variable "repositories" {
  description = "Repository names, e.g. [\"backend\", \"frontend\"]. One repository per container image."
  type        = set(string)

  validation {
    # ECR naming rules: lowercase letters, digits, and . _ - between them
    condition     = alltrue([for r in var.repositories : can(regex("^[a-z0-9]+([._-][a-z0-9]+)*$", r))])
    error_message = "Repository names must be lowercase letters and digits, optionally separated by '.', '_' or '-'."
  }
}

variable "force_delete" {
  description = "true = destroy deletes a repository even if it still has images. false = safer: destroy fails if images exist."
  type        = bool
}