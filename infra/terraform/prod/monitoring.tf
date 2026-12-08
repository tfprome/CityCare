# The AWS backstop: reports "PROD is down" even while the monitoring VM on the PC is off (BR-05.4).
#   - here: a CloudWatch alarm on the EC2 status checks (the server itself is dead or impaired)
#   - in the cluster: the health-alert CronJob (k3s/prod/60-health-alert.yaml) checks the app through
#     Traefik every 5 minutes and publishes to SNS with role-alert (the app is down)
# Both send email through the SNS topic in ../persistent. Day-to-day health checks and dashboards come
# from the monitoring VM. Known gap: k3s itself down on a healthy server is not reported while the PC is off.
#
# There is no public health probe (Lambda): ingress is limited to var.allowed_ingress_cidrs.

resource "aws_cloudwatch_metric_alarm" "status_check" {
  alarm_name          = "${local.prefix}-alarm-ec2-status"
  alarm_description   = "CityCare PROD server failed its EC2 status checks"
  namespace           = "AWS/EC2"
  metric_name         = "StatusCheckFailed"
  dimensions          = { InstanceId = aws_instance.app.id }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 3
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  # The server is stopped every night: no data then must not raise an alarm.
  treat_missing_data = "notBreaching"
  alarm_actions      = [local.persistent.sns_topic_arn]
  ok_actions         = [local.persistent.sns_topic_arn]

  tags = { Name = "${local.prefix}-alarm-ec2-status" }
}
