# ARD-015 · Backups: database dumps to S3

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 24 Dec 2026

## 1. Status
**Accepted.** In use since 21 Dec 2026 (Redmine #661115).

## 2. Context
Must-have 6: backups exist, a restore is proven, and the possible data loss is known (at most 24 hours). The server is stopped at 19:00 on working days.

## 3. Decision
A CronJob at **18:30 on working days** runs `mysqldump` and `mongodump`, writes the files with checksums to S3, and keeps them 14 days. `k3s/prod/restore.sh` restores one database or all of them. DEV has no backup: its data is generated.

## 4. Options considered
| Option | Why not |
|---|---|
| EBS snapshots | Restore the whole disk only, not one database. |
| AWS Backup | Not on the list of allowed services. |
| Database replicas | No memory for them on one node, and they copy a wrong delete too. |
| Hourly backups | Less data at risk, but more load. One working day is within the requirement. |

## 5. Why this choice
A dump can be restored into any empty database, also after a full rebuild. The database images already contain the tools.

## 6. Consequences
**Positive**
- Restore proven in PROD: two databases in 163 s, all counts equal (22 Dec 2026).
- The backup job can write only to its own folder and only read the databases.

**Negative, and how it's handled**
- **Up to one working day of data can be lost.** Stated in the [Recovery Plan](../recovery.md).
- **If the server is stopped before 18:30, there is no backup that day.** Run one by hand first.
- **MySQL and MongoDB are not dumped at exactly the same moment.** Records in different services can differ by seconds.

## 7. Links
[Restore rehearsal](../restore-rehearsal.md) · `k3s/prod/70-db-backup.yaml` · [Technical Specification §4.12](../technical-specification.md)
