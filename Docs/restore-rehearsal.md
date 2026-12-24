# Restore and restore rehearsal (RTO and RPO)

Redmine **#661116** · WBS 4.1.2 · BRD BR-06.2 ("a restore shall be rehearsed, scripted and timed"), BR-06.3 (RPO ≤ 24 h, RTO measured and stated).
The backups come from #661115: `k3s/prod/70-db-backup.yaml`, see `k3s/prod/README.md`, "Backups".

## 1. What can be restored

Each backup run is one folder: `s3://trainee-<id>-citycare-s3-backup1/db/<YYYY-MM-DD>/<HHMMSS>/`. It is kept 14 days.

| Database | Engine | Service | File in the run |
|---|---|---|---|
| `hcm_appointments` | MySQL | appointment-service | `mysql.sql.gz` |
| `hcm_billing` | MySQL | billing-service | `mysql.sql.gz` |
| `hcm_auth` | MongoDB | auth-service | `mongo-hcm_auth.archive.gz` |
| `hcm_patients` | MongoDB | patient-service | `mongo-hcm_patients.archive.gz` |
| `hcm_notifications` | MongoDB | notification-service | `mongo-hcm_notifications.archive.gz` |

A restore **replaces** each chosen database as a whole, so it is exactly as it was when the backup started. Database users and their rights are not in the dumps, and a restore does not touch them. The init scripts and `deploy.sh` keep them.

## 2. How to restore (runbook)

From your PC, with the PROD instance running:

```bash
k3s/prod/restore.sh --list                                   # complete runs, oldest first
k3s/prod/restore.sh --backup 2026-12-22/183004 --db hcm_billing   # one database
k3s/prod/restore.sh                                          # all five, from the latest run
```

1. **Check:** the script checks that the run is complete (`SHA256SUMS` present) and holds the chosen databases.
2. **Confirm:** you type `restore` to go on.
3. **Restore Job:** the script applies `k3s/prod/71-db-restore.yaml` as Job `db-restore-<time>`:
   - `download` copies the run with `role-backup`, then checks every file against `SHA256SUMS`. A damaged file stops the restore before anything is dropped.
   - `restore-mysql` then `restore-mongo` drop and restore each database. Root credentials come from the `mysql-admin` and `mongo-admin` Secrets.
4. **Services:** the script restarts the services of those databases and waits until they are Ready.
5. **Health:** it checks `/api/health` on the public IP.
6. **Timings:** it prints the restore Job's time and the total.

Whole server or data volume lost: first rebuild PROD (`infra/terraform/README.md`, "Rebuild drill"). Then run `deploy.sh`; the init scripts create empty databases and the users. Then run `restore.sh` for all five.

## 3. The rehearsal

```bash
k3s/prod/restore-rehearsal.sh            # drops hcm_billing (MySQL) and hcm_patients (MongoDB)
```

1. **BEFORE:** `/api/health` 200, then the exact row and document count of every table and collection.
2. **Fresh backup:** a Job from CronJob `db-backup`, the same job as every evening.
3. **The loss:** `DROP DATABASE hcm_billing` and `dropDatabase()` on `hcm_patients`.
4. **Detection:** `/api/health` is watched for 30 s.
5. **Restore:** `restore.sh --backup <that run> --db hcm_billing,hcm_patients --yes`.
6. **AFTER:** the counts again. Every table and collection must match BEFORE, or the rehearsal fails.
7. **Report:** `reports/restore-rehearsal-<time>.md`, with the timeline, RTO, RPO, counts and the restore log.

Run it outside pipeline runs. billing-service and patient-service are unavailable during it.

## 4. RTO and RPO

| | Target | Measured / stated |
|---|---|---|
| **RPO** | ≤ 24 h (BR-06.3) | **One working day by design.** The backup runs at 18:30 on working days. The server stops at 19:00 and nothing is written while it is stopped. Worst case: data written between 18:30 and a failure the next working day before 18:30. Rehearsal (fresh backup): 66 s |
| **RTO** | measured | **163 s** for two databases (22 Dec 2026): from the loss to data back, services healthy and counts checked |

## 5. Results

### DEV pre-test of the restore logic (21 Dec 2026)

The real `restore-mysql.sh` and `restore-mongo.sh` from `71-db-restore.yaml` were run inside the DEV database pods. Only the host and file paths differed. Test data: a temporary table with 3 rows in `hcm_billing` and a temporary collection with 3 documents in `hcm_patients`.

| Step | Result |
|---|---|
| Dump, then drop `hcm_billing` and `hcm_patients` | the test rows and documents were gone |
| Restore `hcm_billing` only, out of the two-database `mysql.sql.gz` | 4 tables back, 2 s; `hcm_appointments` not touched |
| Restore `hcm_patients` | "3 document(s) restored successfully. 0 failed", about 7 s |
| Counts before = after | match on all 10 tables and collections |
| Services restarted, `/api/health` | 200 |

Test data removed afterwards. This checks the restore logic only. The timed evidence is the PROD rehearsal below.

### PROD rehearsal

From `reports/restore-rehearsal-20261222-105655.md`. Result: **PASS**.

| Date | Lost | Backup used | Detection | Restore Job | RTO (loss to verified) | RPO (rehearsal) | Counts |
|---|---|---|---|---|---|---|---|
| 22 Dec 2026 | `hcm_billing`, `hcm_patients` | `2026-12-22/105859` (made for the rehearsal) | **not detected** within 30 s: `/api/health` still answered 200 | 28 s | **163 s** | 66 s | equal on all 4 tables and collections |

`/api/health` does not notice a missing database. After data errors, check the databases themselves.
