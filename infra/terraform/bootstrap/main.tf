# Bootstrap layer: only the S3 bucket that holds the Terraform state of the other stacks.
# Its own state stays local (gitignored), because a stack cannot keep its state in a bucket it creates.
# Apply it once, first; destroy it last, at handover (README.md has the order).

terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

locals {
  prefix = "trainee-${var.trainee_id}-citycare"
}

provider "aws" {
  region = var.region

  # The five required tags (AWS guideline §3). Name is set per resource.
  default_tags {
    tags = {
      Owner       = "trainee-${var.trainee_id}"
      Project     = "citycare"
      Environment = "prod"
      CostCenter  = "bjit-academy-ysd6-devops-cloud-final-project"
    }
  }
}

resource "aws_s3_bucket" "state" {
  bucket        = "${local.prefix}-s3-iac-state"
  force_destroy = true # only so the handover destroy leaves nothing behind

  tags = { Name = "${local.prefix}-s3-iac-state" }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Versioning lets a broken state file be rolled back to the previous version.
resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled"
  }
}

output "state_bucket" {
  value = aws_s3_bucket.state.bucket
}
