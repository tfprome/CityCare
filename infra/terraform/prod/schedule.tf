# Daily stop and start (AWS guideline §5).
# EventBridge Scheduler calls EC2 directly (universal target), so no Lambda is needed to start or stop.
#
# The schedules live in the built-in "default" group on purpose. Schedules cannot carry tags, but a
# custom group cannot be deleted under the trainee policy: DeleteScheduleGroup needs
# scheduler:DeleteSchedule on schedule/<group>/*, and the policy allows only schedule/*/trainee-<id>-*.
# Every schedule name starts with the trainee prefix instead.

# Holidays: the server is not started on a date in var.holiday_dates. Cron cannot skip single dates,
# so the weekday start is split into windows around the holidays (start_date / end_date). With
# holidays 16 and 25 Dec 2026:
#   start                        until 16 Dec 00:00   last start Tue 15 Dec 09:00 (stop at 19:00 as usual)
#   start-after-20261216         17 Dec - 24 Dec      first start Thu 17 Dec 09:00
#   start-after-20261225         from 26 Dec          first start Mon 28 Dec 09:00
# A window is dropped once its last start (09:00 on its last day) has passed: AWS refuses a schedule
# that can never fire again (an empty StartDate becomes "now"). So on 15 Dec after 09:00 "start" is
# deleted, and nothing starts the server until 17 Dec. A start date in the past is cleared, so a later
# apply (for example the rebuild drill) never sends AWS a past date. With no holidays this is the
# single schedule "start", as before.
locals {
  # Midnight Asia/Dhaka (var.schedule_timezone, UTC+6, no daylight saving) in UTC, as AWS stores it.
  dhaka_midnight_offset = "-6h" # the day after: +18h
  # A window ends at midnight; its last start is 09:00 (var.start_cron) the day before: 24h - 9h = 15h.
  last_start_before_end = "-15h"
  holidays              = sort(distinct(var.holiday_dates))
  start_windows_all = [for i in range(length(local.holidays) + 1) : {
    key   = i == 0 ? "begin" : "after-${replace(local.holidays[i - 1], "-", "")}"
    name  = i == 0 ? "${local.prefix}-schedule-start" : "${local.prefix}-schedule-start-after-${replace(local.holidays[i - 1], "-", "")}"
    start = i == 0 ? null : timeadd("${local.holidays[i - 1]}T00:00:00Z", "18h")
    end   = i == length(local.holidays) ? null : timeadd("${local.holidays[i]}T00:00:00Z", local.dhaka_midnight_offset)
  }]
  start_windows = {
    for w in local.start_windows_all : w.key => {
      name  = w.name
      start = w.start != null && timecmp(coalesce(w.start, "1970-01-01T00:00:00Z"), plantimestamp()) > 0 ? w.start : null
      end   = w.end
    }
    if(w.end == null || timecmp(timeadd(coalesce(w.end, "1970-01-01T00:00:00Z"), local.last_start_before_end), plantimestamp()) > 0)
    && (w.start == null || w.end == null || timecmp(coalesce(w.start, "1970-01-01T00:00:00Z"), coalesce(w.end, "1970-01-01T00:00:00Z")) < 0)
  }
}

moved {
  from = aws_scheduler_schedule.start
  to   = aws_scheduler_schedule.start["begin"]
}

resource "aws_scheduler_schedule" "start" {
  for_each                     = local.start_windows
  name                         = each.value.name
  description                  = "Start the CityCare PROD server every working morning (not on holidays)"
  schedule_expression          = var.start_cron
  schedule_expression_timezone = var.schedule_timezone
  start_date                   = each.value.start
  end_date                     = each.value.end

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

