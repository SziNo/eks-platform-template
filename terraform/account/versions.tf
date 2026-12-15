terraform {
  # Root module: pin with ~> (allows 1.16+, but not 2.0)
  required_version = "~> 1.16"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.0" # zips the Lambda source files (archive_file)
    }
  }

  # No backend block: like the bootstrap, this root keeps its small state LOCALLY.
  # It must outlive every teardown, and the state bucket of the other roots is deleted by the teardown.
}
