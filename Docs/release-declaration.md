# Release Declaration: CityCare v1.0.0

Final freeze, 24 Dec 2026 · WBS 5.2.2 · trainee 30256.
This document states what is in PROD, its measured results, its cost and its known issues.

## 1. Release

| | |
|---|---|
| Release tag | `v1.0.0` (annotated Git tag) |
| Commit | `1c3e31994a8671a649d4e2d90d92d528211cfd89` on `main` (PR #57, 24 Dec 2026, 14:25) |
| Last deploy to PROD | commit `0f5d74fb3b28`, 23 Dec 2026, 20:41 |
| Difference between the two | documents only; the code of all 7 services is the same |
| PROD | one `t3a.medium` with k3s, AWS `us-east-1`, instance `i-0780bc0095b711dd7` |
| State at declaration | stopped on 24 Dec at 17:02; next scheduled start **Mon 28 Dec, 09:00** (Asia/Dhaka) |

The tag is a label. It does not start a deployment.

## 2. What is in PROD

### Application

Each version is the Git commit from which the image was built. PROD runs images by digest, so the content cannot change.

| Service | Version | Image digest (`sha256:`) |
|---|---|---|
| frontend | `bfda4d7a0b60` | `564ccc2c4e7f492a87b94f7cc0bd2bd863ae633b8b634e0f5e833fa1837688c3` |
| api-gateway | `580a394aca5b` | `0520a194a501aababc8016e1107a8f984b94a307aa34d83275dd6d109a78f374` |
| auth-service | `bfda4d7a0b60` | `c017f1d6853a0b4250107c6583bb388bb7b04f90d1f37a4beb3961545a41bc2b` |
| patient-service | `bfda4d7a0b60` | `95817597b28c6507778922fc5325cf75d4cbbcd2447efb31ee957cda982edd01` |
| appointment-service | `bfda4d7a0b60` | `1ef3a1c5ab5ea730fa70efefd3a1771f03108b1957cc196aa1cfa0346015ef9a` |
| billing-service | `d55459942269` | `b8ef934e1c1ef8142aac18f451f6a068bfe56cc5f632dac6ef4ea65ce46fa9a1` |
| notification-service | `626819f86606` | `047c5559461d6a3bf1e7718c3da68ff706f9b9b1891e2ca6282c071b67d155ea` |

The versions differ because only a changed service is rebuilt. On 24 Dec at 12:25, the running pods were compared with ECR and with the images in DEV: **all 7 matched**.

### Databases and tools

| Part | Version |
|---|---|
| MySQL, MongoDB, RabbitMQ | `mysql:8.4`, `mongo:7`, `rabbitmq:3.13-management` |
| Email test server | MailHog v1.0.1 |
| Monitoring | Prometheus v3.17.0, Alertmanager v0.35.1, Loki 3.7.11, Alloy v1.23.0, Grafana 11.6.16 |
| Exporters | kube-state-metrics v2.21.0, node-exporter v1.13.1, mysqld-exporter v0.21.0, mongodb-exporter 0.56.0 |
| Daily report | Databricks job `citycare-daily-report` (`data/databricks.yml`) |

These are the versions set in the manifests of the tagged commit.

## 3. Measured results

All results are from PROD.

| Area | Measure | Target | Result | Date |
|---|---|---|---|---|
| Service level | Availability | 99.5 % over 7 days | 100 %, but **only about 12 hours of data** (§5, no. 1) | 24 Dec |
| Service level | Requests under 0.5 s | 95 % over 7 days | 99.7 %, same period | 24 Dec |
| Recovery | Two deleted databases restored | – | **163 s**, no data lost (backup was 66 s old) | 22 Dec |
| Recovery | Server destroyed and rebuilt from code | – | **19 min 4 s**, no data lost | 23 Dec |
| Recovery | Service pod killed | – | 14 s | 22 Dec |
| Recovery | RabbitMQ killed | – | 53 s | 22 Dec |
| Recovery | Server rebooted | – | 152 s | 22 Dec |
| Data loss (RPO) | Age of the last backup | at most 24 h | by design one working day; **not met on 24 Dec** (§5, no. 2) | – |
| Operation | Scheduled 09:00 start until every service is ready | – | 109 s | 24 Dec |
| Release | Bad version released through Jenkins | – | rolled back by itself; no request failed because of the release | 21 Dec |
| Security | Database and broker rights | all pass | 41 of 41 | 23 Dec |
| Security | Open ports, SSH, CORS | all pass | 15 of 15 | 23 Dec |
| Security | Network and pod security | all pass | 100 of 104 (§5, no. 6); every traffic check passed | 23 Dec |
| Data | Same day reported twice, and rebuilt from raw (test schema) | identical | identical | 23 Dec |
| Capacity | Memory in use | – | 2.65 GiB (70 %) | 24 Dec |

The security checks ran on the morning of 23 Dec, before the server was rebuilt that evening. The rebuild used the same code, but the checks were not repeated on the new server.

## 4. Cost

| | |
|---|---|
| Billed, 1–22 Dec 2026 | **$4.69** |
| Expected per full month | **≈ $12.9** (estimate was $13–16) |
| Same server running 24/7 | ≈ $33.5 |

The server runs from 09:00 to 19:00, Monday to Friday. December is not a full month: the server was first billed on 8 Dec. AWS can still correct these figures. Details: [Cost Report](cost-report.md).

## 5. Known issues

| # | Issue | Effect | Plan |
|---|---|---|---|
| 1 | The 7-day service level is not proven. Monitoring history is lost when the server is rebuilt, as on 23 Dec | Only about 12 hours are counted, mostly while the server was stopped | The history fills again while PROD runs |
| 2 | **No backup exists for 24 Dec.** The server was stopped at 17:02, before the 18:30 backup | The newest backup is from 23 Dec, 20:19. If the data disk is lost, all changes from 24 Dec are lost | Back up by hand after the start on 28 Dec; always back up before an early stop |
| 3 | One server, no high availability | A server failure means downtime | Accepted: the AWS rules allow one server |
| 4 | No trusted TLS certificate | Logins cross the network unencrypted | Open to the office addresses only; needs a domain before real use |
| 5 | The rollback test in PROD ran before deployment moved to SSM Run Command | The current path has not been tested with a bad release | Repeat the test |
| 6 | The frontend container starts as root (1 of the 4 failed checks; the other 3 are a standard Kubernetes right without risk here) | Weaker isolation than the other services | Limited by a read-only filesystem; use an unprivileged nginx image |
| 7 | ECR keeps 10 image entries per service, and one release uses several. The Runbook and Cost Report say "the last 10 images" | Fewer than 10 releases can be restored (5 for appointment-service) | Raise the limit and correct the text |
| 8 | An event sent while RabbitMQ fails can be lost | An invoice, patient profile or email can be missing | Publisher confirms or an outbox table |
| 9 | A lost database is not noticed by `/api/health` | Users may notice first | Add a check for missing data |
| 10 | Loss of the data disk was not rehearsed as a whole | Recovery time unknown | Rebuild and restore were tested separately |
| 11 | The k3s, MySQL, MongoDB and RabbitMQ versions are not fully pinned | A rebuild can install a newer version. MySQL and MongoDB already differ between DEV and PROD | Pin exact versions |
| 12 | The public address changes at every start | Users need the new address each day | [Runbook §2](runbook.md#2-before-you-start) prints it |

Smaller gaps are in the [Technical Specification §7](technical-specification.md#7-known-gaps-and-follow-ups) and the [Recovery Plan §5](recovery.md#5-not-tested-and-known-limits).

## 6. Declaration

`v1.0.0` is the final release of CityCare. After the freeze, nothing more is merged or deployed, and the tag is not moved.

| | |
|---|---|
| Declared by | Prome, trainee 30256 |
| Date | 24 Dec 2026 |

**Documents:** [Architecture](architecture.md) · [Technical Specification](technical-specification.md) · [Runbook](runbook.md) · [Recovery Plan](recovery.md) · [Cost Report](cost-report.md) · [Data pipeline](data-pipeline.md)
**Evidence to attach on Redmine:** the test reports listed in the [Recovery Plan §6](recovery.md#6-evidence), and `edge-20261223-101650.md`, `network-20261223-094423.md`, `db-users-20261223-094221.md` and `rerun-20261223-111631.md` from `reports/`.
