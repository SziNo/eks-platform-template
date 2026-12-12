# ==========================================================================================
# ECR: one repository per container image. CI pushes here (phase 4 ecr-push role),
# the nodes pull from here (node role: AmazonEC2ContainerRegistryPullOnly, phase 2).
# Same account => no repository policy needed. A repository policy (resource-based policy, md 4.3)
# would only be needed if another AWS account had to pull (md 14.1).
# ==========================================================================================

locals {
  # Lifecycle rules (fixed in the module: housekeeping, not a project decision)
  untagged_expire_days = 7  # images without a tag (e.g. overwritten builds) are deleted after 7 days
  max_image_count      = 30 # at most 30 images per repository; the oldest ones are deleted first
}

resource "aws_ecr_repository" "this" {
  for_each = var.repositories

  name = "${var.name}/${each.key}" # e.g. szino-project/backend: the project name groups the repositories

  # IMMUTABLE: a pushed tag (e.g. a commit SHA) can never be overwritten, so what was deployed is exactly
  # what is in the registry. Consequence: CI tags images with the commit SHA, never a reused tag like "latest".
  image_tag_mutability = "IMMUTABLE"

  # Basic vulnerability scan on every push (free); findings are visible in the console and via the API
  image_scanning_configuration {
    scan_on_push = true
  }

  # Encryption at rest with AWS-managed keys (free; KMS would give more control, but costs money)
  encryption_configuration {
    encryption_type = "AES256"
  }

  # true: `terraform destroy` deletes the repository even with images in it (needed for a short-lived test env).
  # false: destroy fails while images exist, so production images are never lost by accident.
  force_delete = var.force_delete
}

# Housekeeping: ECR storage costs money and is never cleaned up by itself
resource "aws_ecr_lifecycle_policy" "this" {
  for_each = aws_ecr_repository.this # same keys as the repositories

  repository = each.value.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Delete untagged images after ${local.untagged_expire_days} days"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = local.untagged_expire_days
        }
        action = { type = "expire" }
      },
      {
        # A rule with tagStatus "any" must have the LOWEST priority (highest number): it applies to everything
        rulePriority = 2
        description  = "Keep only the last ${local.max_image_count} images"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = local.max_image_count
        }
        action = { type = "expire" }
      },
    ]
  })
}