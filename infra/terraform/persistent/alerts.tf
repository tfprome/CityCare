# Alerts from AWS (EC2 status-check alarm, Lambda health probe) go to this topic by email.
# Kept here so a PROD rebuild does not need the email subscription confirmed again.
resource "aws_sns_topic" "alerts" {
  name = "${local.prefix}-sns-alerts"

  tags = { Name = "${local.prefix}-sns-alerts" }
}

# AWS sends a confirmation email once; the subscription is pending until it is clicked.
resource "aws_sns_topic_subscription" "email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}
