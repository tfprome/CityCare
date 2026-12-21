output "instance_id" {
  description = "Use it for SSM: aws ssm start-session --target <instance_id>"
  value       = aws_instance.app.id
}

output "public_ip" {
  description = "Changes at every start (no Elastic IP). Read it again after each start."
  value       = aws_instance.app.public_ip
}

output "prod_url" {
  value = "http://${aws_instance.app.public_ip}.sslip.io"
}

output "kubectl_tunnel" {
  description = "Port-forward the k3s API to localhost:6443 through SSM (no open port)."
  value       = "aws ssm start-session --target ${aws_instance.app.id} --document-name AWS-StartPortForwardingSession --parameters portNumber=6443,localPortNumber=6443"
}

# Filled into k3s/prod/60-health-alert.yaml by deploy.sh.
output "alert_role_arn" {
  value = aws_iam_role.alert.arn
}

output "backup_role_arn" {
  description = "Role of the db-backup CronJob (k3s/prod/70-db-backup.yaml); deploy.sh fills it in."
  value       = aws_iam_role.backup.arn
}

output "sns_topic_arn" {
  value = local.persistent.sns_topic_arn
}
