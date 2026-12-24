# ARD-016 · Daily report: raw files in S3, processed in Databricks

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 24 Dec 2026

## 1. Status
**Accepted.** In use since 23 Dec 2026 (Redmine #661125 to #661127); the path was first tested on 7 Dec 2026.

## 2. Context
Must-have 8: a daily business report, checked, safe to run again, with the raw data kept. The data guideline requires Databricks. Its Free Edition cannot read our S3 and has a small daily quota.

## 3. Decision
A CronJob at **09:30 on working days** exports all finished days from MySQL. It writes each day once to S3, **pushes** the same files to a Databricks volume, and starts one Databricks job: bronze (as exported), silver (cleaned, 5 checks), gold (report), dashboard.

## 4. Options considered
| Option | Why not |
|---|---|
| Databricks reads S3 | Not possible in the Free Edition. |
| Databricks reads MySQL | The database would have to be public. |
| Export at night | The server is stopped. |
| Athena, or a script on the cluster | Does not meet the data guideline. |

## 5. Why this choice
The raw files can rebuild every report. `MERGE` on the record's key gives the same result when a day runs again. A failed check leaves the old report in place.

## 6. Consequences
**Positive**
- A repeated day and a full rebuild gave identical tables (test schema, 23 Dec 2026).
- The export user can read only the needed columns: no diagnosis, prescription or notes.

**Negative, and how it's handled**
- **The raw files and bronze tables contain patient names and emails.** Bucket and workspace stay private; silver and gold hold no patient details.
- **The report is one day behind,** by design: only finished days are reported.
- **Free Edition can run out of quota.** The next run tries every unfinished day again.

## 7. Links
[Data pipeline](../data-pipeline.md) · [Technical Specification §4.13](../technical-specification.md)
