# Read by ../prod through terraform_remote_state.

output "raw_bucket" {
  value = aws_s3_bucket.raw.bucket
}

output "raw_bucket_arn" {
  value = aws_s3_bucket.raw.arn
}

output "backup_bucket" {
  value = aws_s3_bucket.backup.bucket
}

output "backup_bucket_arn" {
  value = aws_s3_bucket.backup.arn
}

output "ecr_repository_urls" {
  value = { for app, repo in aws_ecr_repository.app : app => repo.repository_url }
}

output "ecr_repository_arns" {
  value = [for repo in aws_ecr_repository.app : repo.arn]
}

output "az" {
  value = var.az
}

output "data_volume_id" {
  value = aws_ebs_volume.data.id
}

output "sns_topic_arn" {
  value = aws_sns_topic.alerts.arn
}

output "data_volume_size" {
  value = aws_ebs_volume.data.size
}

output "ci_user_name" {
  description = "IAM user whose access key is the Jenkins credential aws-citycare (create the key by hand)."
  value       = aws_iam_user.ci.name
}

output "ci_role_arn" {
  description = "Role that every AWS call of the pipeline runs as (ci/scripts/lib.sh aws_ci_role)."
  value       = aws_iam_role.ci.arn
}
