# Persistent layer: resources that must survive a destroy and rebuild of PROD (BR-02.3).
#   main.tf    the raw data bucket (data guideline: never edited or deleted)
#   backup.tf  the backup bucket (nightly mysqldump / mongodump)
#   ecr.tf     one image repository per service (PROD runs the same digest after a rebuild)
#   ebs.tf     the data volume of MongoDB, MySQL and RabbitMQ
#   alerts.tf  the SNS topic and email subscription (no new confirmation click after a rebuild)
#   iam-ci.tf  the Jenkins CI user and CI role (ECR push, Run Command on the node, s3://…backup1/ci/)
# State: S3 bucket from ../bootstrap, see backend.tf.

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

# Raw daily exports: <table>/date=YYYY-MM-DD/. Never edited or deleted (data guideline §1).
resource "aws_s3_bucket" "raw" {
  bucket        = "${local.prefix}-s3-data-raw"
  force_destroy = true # only so the handover destroy leaves nothing behind

  tags = { Name = "${local.prefix}-s3-data-raw" }
}

resource "aws_s3_bucket_public_access_block" "raw" {
  bucket                  = aws_s3_bucket.raw.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "raw" {
  bucket = aws_s3_bucket.raw.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# SSE-S3: free; SSE-KMS would add per-request KMS charges.
resource "aws_s3_bucket_server_side_encryption_configuration" "raw" {
  bucket = aws_s3_bucket.raw.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Versioning keeps any accidental overwrite or delete recoverable.
resource "aws_s3_bucket_versioning" "raw" {
  bucket = aws_s3_bucket.raw.id
  versioning_configuration {
    status = "Enabled"
  }
}
