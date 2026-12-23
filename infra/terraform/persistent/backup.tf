# Nightly mysqldump and mongodump files, written by the backup CronJob (role-backup in ../prod).
resource "aws_s3_bucket" "backup" {
  bucket        = "${local.prefix}-s3-backup1"
  force_destroy = true # only so the handover destroy leaves nothing behind

  tags = { Name = "${local.prefix}-s3-backup1" }
}

resource "aws_s3_bucket_public_access_block" "backup" {
  bucket                  = aws_s3_bucket.backup.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "backup" {
  bucket = aws_s3_bucket.backup.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "backup" {
  bucket = aws_s3_bucket.backup.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Backups, deploy bundles and command output are kept for var.backup_retention_days, so the cost stays flat.
# ci/runs/ does not expire: ci/runs/current/images.txt is what a PROD rebuild deploys (a few KB in all).
resource "aws_s3_bucket_lifecycle_configuration" "backup" {
  bucket = aws_s3_bucket.backup.id

  dynamic "rule" {
    for_each = { backups = "db/", ci-bundles = "ci/bundles/", ci-output = "ci/output/" }
    content {
      id     = "expire-${rule.key}"
      status = "Enabled"
      filter {
        prefix = rule.value
      }
      expiration {
        days = var.backup_retention_days
      }
    }
  }

  rule {
    id     = "abort-incomplete-uploads"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}
