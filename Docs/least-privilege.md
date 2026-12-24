# Least-privilege database and broker users

Redmine **#661119** · WBS 4.2.1 · acceptance: "No service uses root".
Each service logs in to its database and to RabbitMQ with its own user, which may touch only that service's own data.
The check is the script `k3s/prod/check-db-users.sh` (read-only). Its table goes in §4.

## 1. Who logs in as whom (PROD)

| Service | Database user | Rights | Broker user | Broker rights (vhost `/`) |
|---|---|---|---|---|
| auth-service | `auth_svc` (MongoDB) | `readWrite` on `hcm_auth` | `auth_svc` | `^(hcm\.events\|auth-service\..*)$` |
| patient-service | `patient_svc` (MongoDB) | `readWrite` on `hcm_patients` | `patient_svc` | `^(hcm\.events\|patient-service\..*)$` |
| notification-service | `notification_svc` (MongoDB) | `readWrite` on `hcm_notifications` | `notification_svc` | `^(hcm\.events\|notification-service\..*)$` |
| appointment-service | `appointment_svc` (MySQL) | SELECT, INSERT, UPDATE, DELETE, CREATE, INDEX, REFERENCES on `hcm_appointments` | `appointment_svc` | `^(hcm\.events\|appointment-service\..*)$` |
| billing-service | `billing_svc` (MySQL) | the same, on `hcm_billing` | `billing_svc` | `^(hcm\.events\|billing-service\..*)$` |

The other users. None of them is used by a service.

| User | Used by | Rights |
|---|---|---|
| MySQL `root`, MongoDB `root` | `deploy.sh` (it creates the users), the restore Job, the drills (counts) | everything; the password is in SSM and in the database pod's environment only |
| MySQL `exporter`, MongoDB `exporter` | the Prometheus exporters | MySQL: PROCESS, REPLICATION CLIENT, SELECT on `performance_schema`, at most 3 connections; MongoDB: `clusterMonitor` and `read` on `local` |
| MySQL `backup`, MongoDB `backup` | the backup CronJob (#661115) | MySQL: SELECT, SHOW VIEW, TRIGGER, LOCK TABLES, EVENT on the two app schemas, SHOW_ROUTINE, at most 2 connections; MongoDB: the built-in `backup` role |
| MySQL `extract` | the data-extract CronJob (#661125) | SELECT on the exported columns of `appointments`, `doctors` and `invoices`, at most 2 connections. Not on diagnosis, prescription, notes, payments or any other table |
| RabbitMQ `hcm` | people, for operations (management UI through `kubectl port-forward`) | administrator. No service uses it any more |

### Why these rights

- **MySQL:**
  - The services run only SELECT, INSERT, UPDATE and DELETE (with `SELECT … FOR UPDATE` in transactions), plus `CREATE TABLE IF NOT EXISTS` when they start (`services/*/src/db.js`). Those statements have indexes and foreign keys, so they need CREATE, INDEX and REFERENCES.
  - Not granted: DROP, ALTER, TRUNCATE (which needs DROP), GRANT OPTION, and any right on another schema or on `*.*`. Before #661119 both users had `ALL PRIVILEGES` on their schema.
- **MongoDB:**
  - `readWrite` on the service's own database is the smallest built-in role that lets a service write.
  - It cannot drop the database (that needs `dbAdmin`), cannot read the other databases, and cannot manage users.
- **RabbitMQ:**
  - Each service may declare, publish to and bind from the one exchange `hcm.events`. It may also declare, bind and consume the queues named after itself (`billing-service.appointments`, …).
  - It cannot touch another service's queue, create other exchanges, use `amq.*`, or open the management UI (no tags).
  - Before #661119 all five services shared the administrator `hcm`.

## 2. Where it is set

| What | File |
|---|---|
| Users and grants on a new, empty volume | `k3s/prod/10-mongo.yaml`, `k3s/prod/11-mysql.yaml` (init scripts) |
| MySQL grants reset on every deploy (also fixes older volumes); the RabbitMQ users created or reset; the per-service Secrets written after that | `k3s/prod/deploy.sh`, step "Service users: MySQL grants and RabbitMQ users" |
| The five broker passwords: SSM `rabbitmq-{auth,patient,appointment,billing,notification}-password` | `infra/scripts/prod-secrets.sh` |
| A service whose Secret changed is restarted, so it logs in with the new user | `k3s/prod/deploy.sh`, step 7 |

The passwords never appear on a command line or in a log. `deploy.sh` pipes them into `mysql`, `mongosh` and `rabbitmqctl` on stdin.

## 3. Rolling it out (once)

1. `infra/scripts/prod-secrets.sh`. It creates only the five new `rabbitmq-*-password` parameters and keeps the others. Do this **before** the change is deployed, or `deploy.sh` stops with "SSM parameter … is missing".
2. Deploy as usual: the pipeline, or `k3s/prod/deploy.sh`. The step above sets the rights. The five services restart once with their own broker user.
3. `k3s/prod/check-db-users.sh`. Copy its table into §4.

## 4. Results

### Tests before PROD (22 Dec 2026, local Docker, same images: mysql:8.4, mongo:7, rabbitmq:3.13)

| Test | Result |
|---|---|
| The MySQL grant statements from `deploy.sh`, run twice on users that had `ALL PRIVILEGES` | idempotent; `SHOW GRANTS` gives exactly the 7 rights on the own schema |
| billing-service's own `CREATE TABLE IF NOT EXISTS` statements (indexes, foreign keys) as `billing_svc`, twice | work |
| As `billing_svc`: DROP TABLE, ALTER TABLE, DROP DATABASE, reading `hcm_appointments`, GRANT | all refused (ERROR 1142 / 1044) |
| As `patient_svc`: read `hcm_auth.users` | refused (Unauthorized); its own `hcm_patients` works |
| The RabbitMQ user step from `deploy.sh`, run twice (the second time with a new password) | idempotent; the new password works |
| amqplib as `billing_svc`: declare `hcm.events`, declare, bind and consume `billing-service.appointments`, publish `invoice.created` | allowed |
| amqplib as `billing_svc`: declare `patient-service.users`, declare another exchange, publish to `amq.topic` | refused (403 ACCESS_REFUSED) |
| `check-db-users.sh` against these containers, with one service Secret pointing at `root` on purpose | 40 of 41 PASS; the root user is reported as FAIL and the script exits 1 |

### PROD

23 Dec 2026, `k3s/prod/check-db-users.sh`: **41 of 41 checks PASS** (`reports/db-users-20261223-094221.md`). Each service uses its own database user and its own broker user, and none uses root.
