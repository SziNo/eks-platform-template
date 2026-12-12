# These values go into the `backend "s3"` block of the other roots (terraform/infra/, terraform/platform/)
output "state_bucket_name" {
  description = "Name of the S3 bucket that stores the Terraform state of the other roots."
  value       = aws_s3_bucket.tfstate.bucket
}

output "region" {
  description = "Region of the state bucket."
  value       = var.region
}