# CityCare · Architecture Decision Records (ARDs)

**Project:** CityCare, a microservices healthcare app moved onto a DevOps platform (DEV on a local k3s VM, PROD on AWS)  
**Owner:** Prome  
**Version:** v2, 24 Dec 2026 (final index, Redmine #661135)

An **architecture decision record** captures one important choice: the problem, the options considered, what was decided, why, and what it costs us. These records are known elsewhere as ADRs. The client's handbook (§5.1) asks for one for every important choice, so that anyone can see *why* the system looks the way it does, not only *what* it is.

Records 001–008 cover the application: **why each service exists**, **why its stack was chosen**, and the message bus. Records 009–017 cover the platform.

Records 011–016 were written down on 24 Dec 2026, after the decisions were already in use. The reasons come from the [Technical Specification](../technical-specification.md) and the code.

## 1. Index

| No. | Record | Decision in one line | Status |
|---|---|---|---|
| 001 | [API gateway](ARD-001-api-gateway.md) | One public entry point in Node.js + Express that routes, rate-limits and hides internal APIs | Accepted |
| 002 | [Auth service](ARD-002-auth-service.md) | Accounts, login and roles in Node.js + Express + MongoDB, issuing JWTs | Accepted |
| 003 | [Patient service](ARD-003-patient-service.md) | Medical files in Node.js + Express + MongoDB, one document per patient | Accepted |
| 004 | [Appointment service](ARD-004-appointment-service.md) | Doctor schedules and bookings in Node.js + Express + MySQL with row locking | Accepted |
| 005 | [Billing service](ARD-005-billing-service.md) | Invoices and payments in Node.js + Express + MySQL with transactions | Accepted |
| 006 | [Notification service](ARD-006-notification-service.md) | Inbox, email and reminders in Python + FastAPI + MongoDB | Accepted |
| 007 | [Frontend](ARD-007-frontend.md) | React + Vite single-page app, built to static files and served by nginx | Accepted |
| 008 | [Messaging (RabbitMQ)](ARD-008-messaging-rabbitmq.md) | One RabbitMQ topic exchange for background work between services | Accepted |
| 009 | [Testing in the pipeline](ARD-009-testing-in-the-pipeline.md) | Lint + unit tests in each Dockerfile's test stage before the build; read-only API smoke test after every rollout | Accepted |
| 010 | [Monitoring in each cluster](ARD-010-monitoring-in-cluster.md) | Prometheus, Alertmanager, Loki, Alloy and Grafana in a `monitoring` namespace in DEV and PROD, instead of a monitoring VM; PROD alerts through SNS | Accepted |
| 011 | [Kubernetes: k3s, plain manifests](ARD-011-kubernetes-k3s-plain-manifests.md) | k3s on one node in DEV and PROD, plain YAML, databases in the cluster | Accepted |
| 012 | [Terraform in three stacks](ARD-012-terraform-three-stacks.md) | PROD can be destroyed and rebuilt while data, images and backups stay | Accepted |
| 013 | [Release pipeline](ARD-013-jenkins-build-once-run-command.md) | Jenkins builds once, PROD runs the same digest after approval, deployed through SSM Run Command | Accepted |
| 014 | [Secrets](ARD-014-secrets-parameter-store.md) | SSM Parameter Store in PROD, generated values in DEV, nothing in Git | Accepted |
| 015 | [Backups](ARD-015-backups-logical-dumps.md) | MySQL and MongoDB dumps to S3 at 18:30 on working days, restored by script | Accepted |
| 016 | [Daily report](ARD-016-data-pipeline-databricks.md) | Write-once raw files in S3, pushed to Databricks for cleaning, checks and the report | Accepted |
| 017 | [No TLS certificate](ARD-017-no-tls-certificate.md) | HTTP for the office addresses only, because the IP changes every day | Accepted |

## 2. The system at a glance

```text
Browser ─▶ frontend (React, nginx) ─▶ api-gateway (Node) ─┬─▶ auth-service         Node   · MongoDB  hcm_auth
                                                          ├─▶ patient-service      Node   · MongoDB  hcm_patients
                                                          ├─▶ appointment-service  Node   · MySQL    hcm_appointments
                                                          ├─▶ billing-service      Node   · MySQL    hcm_billing
                                                          └─▶ notification-service Python · MongoDB  hcm_notifications
                         all services ◀──── RabbitMQ topic exchange "hcm.events" ────▶ background work
```

### Decisions shared by every service

| Decision | Why |
|---|---|
| **One service per business job**, each owning its own database | A failure or change in one area (for example billing) cannot corrupt or block another. Each service can be released alone, which must-have 4 requires. |
| **Two storage technologies**: MongoDB and MySQL | Each is used where it fits best. MongoDB holds flexible, document-shaped data (users, medical files, notifications). MySQL holds data that must stay strictly consistent (schedules, money). The brief requires at least two. |
| **Two languages**: JavaScript (Node.js) and Python | The brief requires more than one. Node.js covers most services with one shared toolset. Python fits the background-heavy notification service. |
| **Database per service, least privilege** | Each MySQL service has its own database and its own user, which can only reach that database (PROD: `k3s/prod/11-mysql.yaml`). No service reads another's tables. They talk through APIs and events only. |
| **Configuration from environment variables** | No secrets in code (must-have 7). The same image runs in DEV and PROD with different settings, which must-have 4 requires. |

## 3. Template

Every record uses the same sections:

1. **Status**: Proposed, Accepted, or Replaced by ARD-xxx, with the date.
2. **Context**: the business job, and why it is a separate service.
3. **Decision**: the service and its stack.
4. **Options considered**: the real alternatives, and why each was not chosen.
5. **Why this stack**: the reasons, tied to the code.
6. **Consequences**: what we gain, what it costs, the risks, and what we do about them.
7. **Links**: related records and requirements.

To change a decision, add a new record that replaces the old one. Mark the old one "Replaced by ARD-xxx" and don't delete it.
