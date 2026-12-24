# Cost Report

Redmine **#661131** · WBS 4.4.1 · must-have 9 ("You know what it costs now and per month, and you keep it low").
Figures read from AWS Cost Explorer on 24 Dec 2026, 08:51 (Asia/Dhaka).

## 1. Summary

| | |
|---|---|
| **Billed, 1–22 Dec 2026** | **$4.69** |
| Billed so far, 1–23 Dec | $4.93 (23 Dec is not complete yet) |
| **Expected per full month** | **≈ $12.9**: ≈ $11.8 as billed under our tag, plus ≈ $1.1 calculated for the public IPv4 address (§2) |
| Estimate in the [Project Plan](project-plan.md#10-cost-estimate-to-be-checked-in-cost-explorer) | $13–16 per month |
| The same server running 24/7 | ≈ $33.5 per month, before CPU credits |

The expected cost is just under the estimate. Stopping the server outside working hours saves about **$22 a month**.

## 2. Estimate and actual

| Item | Estimate per month | Billed 1–22 Dec | Billed 1–23 Dec | Expected per full month | How the month is calculated |
|---|---:|---:|---:|---:|---|
| EC2 `t3a.medium` | $7.5 | $3.48 (92.6 h) | $3.71 (98.6 h) | $8.16 | 21.7 weekdays × 10 h × $0.0376 |
| CPU credits | $2–4 | $0.08 | $0.08 | $1.16 | 21.7 × $0.053, the cost on 22 Dec |
| EBS gp3, 30 GB | $2.4 | $1.10 | $1.12 | $2.40 | 30 GB × $0.08 |
| ECR, S3, data transfer | $0.2–0.3 | $0.03 | $0.03 | $0.07 | current daily cost × 30 |
| SSM, Scheduler, SNS, CloudWatch, Lambda | $0 | $0 | $0 | $0 | inside the free tier |
| **Billed under our tag** | | **$4.69** | **$4.93** | **$11.79** | |
| Public IPv4 | $1 | not shown | not shown; ≈ $0.49 calculated | $1.09 | 217 h × $0.005 |
| **Total** | **$13–16** | | **≈ $5.43** | **≈ $12.88** | |

- **December is not a full month.** The server was first billed on 8 Dec, so $4.69 must not be read as a monthly cost.
- **EC2 is a little higher than estimated:** the server runs 10 h a day, not the 9 h assumed.
- **CPU credits are lower so far, but this is the least certain number.** Unlimited mode started on 21 Dec, so only two complete days are known: $0.025 and $0.053.
- **Public IPv4 is calculated, not billed data.** Cost Explorer shows no IPv4 line under our `Owner` tag. We count it so that the total is not too low.

## 3. Cost per day

| Kind of day | Cost | What is billed |
|---|---:|---|
| Working day, 9–18 Dec | $0.45–0.47 | server about 10 h, disks, images |
| Working day with CPU credits, 21–22 Dec | $0.48–0.51 | the same, plus CPU above the 20 % baseline |
| Weekend or holiday | $0.08 | disks and images only |

IPv4 is not included; it adds about $0.05 per working day.

## 4. Stop and start schedule

EventBridge Scheduler starts and stops the server itself (`infra/terraform/prod/schedule.tf`). Times are Asia/Dhaka.

| | |
|---|---|
| Start | 09:00, Monday to Friday |
| Stop | 19:00, Monday to Friday |
| Weekends | stopped |
| Holidays | not started on 16 and 25 Dec 2026 (`holiday_dates`) |
| Christmas | last stop Thu 24 Dec 19:00, next start **Mon 28 Dec 09:00** |

| Per month | 24/7 (730 h) | With the schedule (217 h) | Saved |
|---|---:|---:|---:|
| EC2 | $27.45 | $8.16 | $19.29 |
| Public IPv4 | $3.65 | $1.09 | $2.56 |
| EBS | $2.40 | $2.40 | $0 |
| **Total, before CPU credits** | **$33.50** | **$11.65** | **$21.85** |

The stop runs only at 19:00. If someone starts the server by hand after that or on a weekend, they must also stop it, or it runs until the next weekday stop.

## 5. What keeps the cost low

- **The schedule**, the biggest saving.
- **One small node:** no NAT gateway, load balancer or Elastic IP.
- **k3s instead of EKS:** no control plane fee, about $73 a month.
- **DEV and Jenkins run on a local VM** and cost nothing on AWS.
- **Old data is removed:** ECR keeps the last 10 images per repository, and backups expire after 14 days.
- **Application logs stay in Loki** on the cluster, not in CloudWatch Logs.

## 6. Cost risks

| Risk | Effect | What to do |
|---|---|---|
| CPU stays above the baseline | $0.05 per vCPU-hour | Check `CPUCredits:t3a` in Cost Explorer; reduce probes or monitoring load |
| The server is left running | ≈ $1 a day for EC2 and IPv4 | Check that it is stopped before weekends and holidays |
| The disks are billed while the server is stopped | $0.08 a day | Destroy them at handover, not before |
| No automatic budget alarm: AWS Budgets is not on the allowed list | An increase is noticed late | Check Cost Explorer twice a week |

At handover, destroy both Terraform stacks and check for anything left: [`infra/terraform/README.md`](../infra/terraform/README.md).

## 7. How the figures were read

```bash
aws ce get-cost-and-usage --region us-east-1 \
  --time-period Start=2026-12-01,End=2026-12-23 \
  --granularity MONTHLY --metrics UnblendedCost UsageQuantity \
  --filter '{"Tags":{"Key":"Owner","Values":["trainee-30256"]}}' \
  --group-by Type=DIMENSION,Key=USAGE_TYPE
```

- **The end date is not included:** `End=2026-12-23` means up to 22 Dec. `End=2026-12-24` gives the second column, and `--granularity DAILY` gives §3.
- **AWS marks all December figures as estimated** until the bill is closed, and recent days can still rise.
- **Only costs with our `Owner` tag are included.** The account is shared, so untagged costs cannot be assigned to us.
- **Each Cost Explorer API request costs $0.01.** No such charge appears under our tag.
- **Infracost was planned but not used.** It forecasts prices from Terraform code; the actual bill is used here instead.
