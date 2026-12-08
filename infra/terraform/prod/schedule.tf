# Daily stop and start (AWS guideline §5).
# EventBridge Scheduler calls EC2 directly (universal target), so no Lambda is needed to start or stop.
#
# The schedules live in the built-in "default" group on purpose. Schedules cannot carry tags, but a
# custom group cannot be deleted under the trainee policy: DeleteScheduleGroup needs
# scheduler:DeleteSchedule on schedule/<group>/*, and the policy allows only schedule/*/trainee-<id>-*.
# Every schedule name starts with the trainee prefix instead.

resource "aws_scheduler_schedule" "start" {
  name                         = "${local.prefix}-schedule-start"
  description                  = "Start the CityCare PROD server every working morning"
  schedule_expression          = var.start_cron
  schedule_expression_timezone = var.schedule_timezone

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = "arn:aws:scheduler:::aws-sdk:ec2:startInstances"
    role_arn = aws_iam_role.scheduler.arn
    input    = jsonencode({ InstanceIds = [aws_instance.app.id] })

    retry_policy {
      maximum_retry_attempts = 3
    }
  }
}

resource "aws_scheduler_schedule" "stop" {
  name                         = "${local.prefix}-schedule-stop"
  description                  = "Stop the CityCare PROD server every working evening"
  schedule_expression          = var.stop_cron
  schedule_expression_timezone = var.schedule_timezone

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = "arn:aws:scheduler:::aws-sdk:ec2:stopInstances"
    role_arn = aws_iam_role.scheduler.arn
    input    = jsonencode({ InstanceIds = [aws_instance.app.id] })

    retry_policy {
      maximum_retry_attempts = 3
    }
  }
}
