# Recovery Plan and Test Report

Redmine **#661134** · WBS 4.5.2 · must-have 6 ("Our data is safe and failures do not scare us").
Version 1, 24 Dec 2026. Daily operation is in the [Runbook](runbook.md).

## 1. Summary

| Question | Answer |
|---|---|
| **How long does recovery take?** | Service, broker or server restart: **14 s to 2.5 min**, by itself. Two lost databases: **2 min 43 s**, with one command. Lost server: **19 min 4 s**, with one command |
| **How much data can be lost?** | **Up to one working day**, if the databases or their disk are lost: everything since the last 18:30 backup. In all the other tested failures, no stored data was lost |
| **Is it proven?** | Yes, in PROD, on 22–24 Dec 2026 ([§4](#4-test-report)). Not proven: loss of the data disk itself ([§5](#5-not-tested-and-known-limits)) |

## 2. What protects the data

| Protection | How |
|---|---|
| Daily backup | 18:30 on working days, before the 19:00 stop: MySQL and MongoDB dumps with checksums, kept 14 days in S3 |
| Separate data disk | The databases and RabbitMQ are on their own EBS disk. It survives a pod restart, a server restart and a rebuild |
| Images | In ECR. The list of running versions is saved in S3 after every deploy |
| Everything else | In Git and Terraform. Passwords are in SSM Parameter Store and are kept in a rebuild |
| Raw report data | Write-once in S3: the report can be rebuilt from it |

**RPO** (possible data loss) is one working day by design; the requirement is at most 24 hours. Nothing is written while PROD is stopped, so nights and weekends add nothing. **RTO** (recovery time) is measured below.

## 3. Recovery plan

Find the case, then follow it. Check first that PROD should be running (Monday to Friday, 09:00–19:00).

| Case | What you see | Action | Time | Possible data loss |
|---|---|---|---|---|
| **A** A service or RabbitMQ stops | one service down | Wait: Kubernetes restarts it. Longer than 5 minutes: [Runbook §7](runbook.md#7-alerts-what-to-do) | 14–53 s | No stored data. With RabbitMQ, an event sent at that moment can be lost |
| **B** The server restarts | site down | Wait 5 minutes | about 2–2.5 min | No stored data; requests in progress fail |
| **C** A bad release | errors after a release | Jenkins rolls back. Otherwise [Runbook §5](runbook.md#5-roll-back) | seconds, once started | None from the rollback |
| **D** A database is lost or damaged | errors, missing data | Steps below | about 3 min for two databases | since the last backup |
| **E** The server is lost | no instance, or it does not start | Steps below | about 20 min | None if the data disk is intact |
| **F** The data disk is lost | empty databases, or the disk is missing | Steps below | not measured: E plus D | since the last backup |

### D. Restore a database

1. If the database still opens, back it up first ([Runbook §9](runbook.md#9-backup-and-restore)).
2. `k3s/prod/restore.sh --list`, and choose a backup from **before** the problem.
3. `k3s/prod/restore.sh --backup <run> --db <database>`, then type `restore`.
4. The script checks the files, restores, restarts the services and checks `/api/health`.
5. Log in and look at a few records. Tell the users which hours of data are missing.

Related databases can disagree after a single restore: an invoice can point to an appointment that is newer than the backup. If that matters, restore all five from the same backup.

### E. Rebuild the server

1. `infra/scripts/prod-up.sh --check`: images, secrets and tools. It changes nothing.
2. Server gone: `make up-prod`. Server still there but broken: `make rebuild-prod`.
3. Read the Terraform plan before typing `yes`. It must not touch `persistent/`.
4. The script waits until the smoke test passes, and prints the new address.

### F. Data disk lost

1. `terraform -chdir=infra/terraform/persistent plan`. It must only create the missing disk. Then `apply`.
2. Bring the server up as in E. The databases start empty, and their users are created.
3. `k3s/prod/restore.sh`: all five databases from the newest backup.
4. Check the counts and log in.

## 4. Test report

All tests ran in **PROD**, except the ones marked DEV.

### Restore and rebuild

| Date | Test | Recovery time | Data lost | Result |
|---|---|---:|---|---|
| 22 Dec | `hcm_billing` and `hcm_patients` deleted, then restored from S3 | **163 s** from the loss until checked; the restore job took 28 s | none: every count matched. Backup 66 s old | PASS |
| 23 Dec | Server destroyed and rebuilt from code | **19 min 4 s**; application ready after 14 min 47 s | none: 25 appointments before and after, test appointment kept, same images | PASS |

The rehearsal used a fresh backup. In a real loss, the backup is up to one working day old.

### Failures

| Date | Failure | Noticed after | Recovery time | Data lost | Result |
|---|---|---:|---:|---|---|
| 22 Dec | Service pod killed (appointment-service) | 1 s | **14 s** | none | PASS |
| 22 Dec | RabbitMQ killed | 1 s | **53 s** | none; 0 unsent events in the logs | PASS |
| 22 Dec | Server drained and rebooted | 4 s | **152 s** | none | PASS |
| 22 Dec | Server stopped and started | – | **115 s** from the start | none | PASS |
| 24 Dec | The real 09:00 start | – | **109 s** until every service was ready | not counted | PASS |

"Data lost" compares the exact number of records in every table and collection before and after.

The morning report of 24 Dec prints 905 s. That is a second api-gateway pod, added by autoscaling at 09:15. The morning value of 22 Dec (19,785 s) is not valid either: the pods had been restarted by other work that day.

### Bad releases

| Date | Test | Result |
|---|---|---|
| 21 Dec | PROD, through Jenkins: a version whose health check fails | Rolled back automatically in 6 s, after the 300 s limit. **No request failed because of the release.** 2 of 6,493 requests timed out while the server was briefly overloaded |
| 21 Dec | DEV, through Jenkins: a version with a broken page | Stopped in DEV after about 12 s with 13 failed requests. It never reached PROD |
| 18 Dec | DEV, script, two runs | Rollback in 2.2 s and 2.3 s, no failed request |
| 20 Dec | DEV, script, on a slow VM | Rollback in 22.3 s, 1 of 411 requests failed. A second run that day stopped before the end and has no result |

### Scheduled backups

The 18:30 backup ran on 22 and 23 Dec; both runs are complete in S3.

## 5. Not tested, and known limits

| Limit | Effect | What to do |
|---|---|---|
| **Case F was never run as a whole.** Its parts were: rebuild (E) and restore (D) | the time is unknown | rehearse it if time allows |
| Only two of the five databases were restored in PROD | the other three use the same script and backup | include all five in the next rehearsal |
| **A lost database was not noticed by `/api/health`** within 30 s | no alert for missing data; users may notice first | on data errors, check the databases even if health says "up" |
| RabbitMQ: an event sent in the seconds of a failure can be lost, with no trace | an invoice, a patient profile or an email can be missing | check by hand after a RabbitMQ failure; publisher confirms are a follow-up ([Failure drills §5](failure-drills.md#5-recovery-time-and-possible-data-loss-per-failure)) |
| One server | every server failure means downtime | accepted: the AWS rules allow one server |
| Backups are in the same AWS account and region as PROD | losing the account loses both | accepted for this project |
| Memory was not recorded during the drills | unknown reserve in the worst moment | on 24 Dec at 09:14: 2.65 GiB used (70 %), 1.33 GiB available |

## 6. Evidence

The full reports are in `reports/` on the engineer's PC (not in Git); attach them to Redmine.

| Test | Report | Guide |
|---|---|---|
| Restore | `restore-rehearsal-20261222-105655.md` | [Restore rehearsal](restore-rehearsal.md) |
| Failures | `failure-drills-20261222-143158.md`, `failure-drills-20261224-091606.md` | [Failure drills](failure-drills.md) |
| Rebuild | `rebuild-drill/20261223-141428/summary.md` | [`infra/terraform/README.md`](../infra/terraform/README.md) |
| Bad release in the pipeline | `probe/20261221-023935-dev-run1/`, `probe/20261221-033939-prod-run2/` | [Pipeline rollback drill](rollback-pipeline-drill.md) |
| Bad release in DEV | `rollback-drill/20261218-112747/`, `20261218-113235/`, `20261220-071802/` | [DEV rollback drill](rollback-drill.md) |
