# Who runs Terraform: we only need the account ID for a globally unique bucket name.
# (Safe here: the account ID is the same whoever runs it. Unlike an admin list, see md 7.6.)
data "aws_caller_identity" "current" {}

locals {
  bucket_name = "${var.project_name}-tfstate-${data.aws_caller_identity.current.account_id}-${var.region}"
}

# ---------- The bucket ----------
resource "aws_s3_bucket" "tfstate" {
  bucket = local.bucket_name

  # Every project's state lives here: a `terraform destroy` must never delete it by accident
  lifecycle {
    prevent_destroy = true
  }
}

# Every state write creates a new version, so a broken state can be restored
resource "aws_s3_bucket_versioning" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  versioning_configuration {
    status = "Enabled"
  }
}

# Encryption at rest with S3-managed keys (free; KMS would give more control, but costs money)
resource "aws_s3_bucket_server_side_encryption_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# The state can contain secrets: the bucket can never become public, not even by mistake
resource "aws_s3_bucket_public_access_block" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Old state versions are deleted after 90 days (keeps the bucket small and cheap)
resource "aws_s3_bucket_lifecycle_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  rule {
    id     = "expire-old-state-versions"
    status = "Enabled"

    filter {} # applies to every object in the bucket

    noncurrent_version_expiration {
      noncurrent_days = 90
    }
  }
}

# ---------- Bucket policy (resource-based policy, md 4.3) ----------
# Explicit Deny for every request that does not use HTTPS. An explicit Deny always wins (md 4.4),
# so not even an admin can read the state over an unencrypted connection.
data "aws_iam_policy_document" "tfstate" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]

    principals {
      type        = "*"
      identifiers = ["*"] # everyone: this is a Deny, so "everyone" is what we want
    }

    resources = [
      aws_s3_bucket.tfstate.arn,        # the bucket itself (e.g. ListBucket)
      "${aws_s3_bucket.tfstate.arn}/*", # the objects in it (e.g. GetObject on the state file)
    ]

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  policy = data.aws_iam_policy_document.tfstate.json
}