# Daily data pipeline and business report

Redmine **#661125** (extract), **#661126** (Databricks job and report), **#661127** (alerts, reruns) · WBS 4.3.1–4.3.3 · BR-08.

Every working morning the finished days are exported from PROD MySQL, kept in S3, pushed to Databricks, cleaned, checked and turned into a report per doctor and specialty.

## 1. Data flow

```mermaid
flowchart LR
  my[("PROD MySQL")] -->|"user extract, SELECT only"| ex["CronJob data-extract<br/>09:30, Mon-Fri"]
  ex -->|"1. write-once"| s3["S3 data-raw<br/>table/date=D/"]
  ex -->|"2. same files"| vol["Databricks volume raw"]
  ex -->|"3. start and wait"| job
  subgraph job["Databricks job citycare-daily-report"]
    br["bronze<br/>as exported"] --> sv["silver<br/>clean, 5 checks, MERGE"] --> gd["gold<br/>daily report"]
  end
  vol --> br
  gd --> dash["AI/BI dashboard"]
  job -->|failed| mail(["Databricks email"])
  ex -->|failed| am(["Alertmanager email<br/>DataExtractFailed"])
```

| Part | File |
|---|---|
| Extract CronJob | `k3s/prod/72-data-extract.yaml` |
| MySQL user `extract`, `invoices.updated_at` | `k3s/prod/deploy.sh`, step "Extract user and daily data extract" |
| Job, schemas, volumes, dashboard | `data/databricks.yml` |
| Notebooks | `data/src/bronze.py`, `silver.py`, `gold.py` |
| Dashboard | `data/dashboards/daily_report.lvdash.json` |
| Demo activity | `data/scripts/generate-activity.sh` |
| Rerun and rebuild proof | `data/scripts/prove-rerun.sh` |

## 2. How it behaves

- **Which days:** every day from `START_DATE` (22 Dec 2026) to yesterday that is not finished yet. Monday covers Friday to Sunday, and a missed run catches up by itself.
- **The first day is a baseline:** it also holds everything created before it, so unpaid balances are right from the first report.
- **What is exported for a day:** appointments and invoices created or changed that day, plus a manifest with the row counts and sums that MySQL counted.
- **Raw is write-once.** S3 refuses an overwrite, and the export role may not delete. A day is complete when its manifest is there.
- **The 7 Dec test files are not used.** They came from a laptop's MySQL, so their IDs would clash with PROD's.

| Number in the report | Day it counts for |
|---|---|
| Booked | the day the booking was made |
| Completed, no-shows, cancelled | the day it was recorded |
| Revenue | the day the invoice was paid |
| Unpaid, overdue | open at the end of that day |

## 3. Data checks

They run before anything in silver or gold changes. If one fails, the run fails, the report stays as it was, and the error names the day and the reason. Every result is kept in `data_checks` and shown on the dashboard.

| Check | Fails when |
|---|---|
| `not_empty` | a working day has no records and no reason was given. An empty weekend is normal: PROD is stopped |
| `no_duplicates` | an invoice number or an appointment is invoiced twice (repeated raw rows are removed first) |
| `required_fields` | a needed field is missing or has the wrong type |
| `values_make_sense` | negative amount, subtotal + tax ≠ total, unknown status, time in the future, or paid without a payment date |
| `totals_match` | row counts, bookings or sums differ from what MySQL counted |

## 4. Privacy

- The user `extract` may read only the exported columns. It cannot read diagnosis, prescription, notes or payments.
- **The raw files and the bronze tables hold patient names, emails, MRNs and visit reasons.** The bucket and the workspace are private: never share them, and never build a report on bronze.
- Silver and gold hold no patient details. Doctor names stay, because the report is per doctor (BR-08.6).

## 5. Runbook

**Did it work today?**
```bash
kubectl -n citycare-prod get cronjob data-extract                 # LAST SCHEDULE, LAST SUCCESSFUL
kubectl -n citycare-prod logs job/<name> --all-containers         # days, files, runs, errors
```

**Run it now** (exports and reports everything that is due):
```bash
kubectl -n citycare-prod create job --from=cronjob/data-extract data-extract-manual-$(date +%s)
```

**Rerun or backfill one day.** The raw files are already in the volume, and nothing is duplicated:
```bash
cd data && databricks bundle run daily_report --params date=YYYY-MM-DD --profile citycare
```

**Fix a failed day.** The error names the day, the step and the reason.

| Reason | What to do |
|---|---|
| `not_empty` and it was a holiday | rerun the day with `--params date=YYYY-MM-DD,allow_empty_reason="Public holiday"` |
| Another data check | find the row in `data_checks` and bronze, then find out how the app wrote it. If the rule is wrong, fix `silver.py`, `databricks bundle deploy`, and rerun the day. Never edit a raw file |
| `no manifest in the volume` | the extract did not deliver that day: read its log, then run it now |
| Quota used up, or Databricks is down | nothing: the next run tries every unfinished day again |
| HTTP 401 or 403 | the Databricks token has expired: create a new one and overwrite `/trainee-30256/citycare/databricks-token` in Parameter Store |

**Rebuild the report from raw.** This drops silver and gold and rebuilds every reported day:
```bash
data/scripts/prove-rerun.sh YYYY-MM-DD --rebuild
```

**Demo activity**, for the next morning's report:
```bash
data/scripts/generate-activity.sh http://<PROD address>
```

## 6. Results

| Date | Test | Result |
|---|---|---|
| 23 Dec 2026 | The same day run again (`prove-rerun.sh`, test schema) | the 3 tables are identical: same rows, same checksum |
| 23 Dec 2026 | Silver and gold dropped and rebuilt from raw (test schema) | identical |

Evidence: `reports/rerun-20261223-111631.md`.
