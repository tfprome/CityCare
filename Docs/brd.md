# CityCare DevOps Platform · Business Requirements Document (BRD)

**Project:** CityCare, a clinic-management app made of microservices, moved onto a production DevOps platform
**Owner:** Prome · **Period:** Tue 1 Dec – Wed 30 Dec 2026 · **Version:** v1, 4 Dec 2026 · **Status:** for approval at Checkpoint 1
**Related:** [Project Plan](project-plan.md) (how I deliver), [WBS](wbs.md) (tasks, dates, hours), [decision records](ard/README.md)

This document states the client's ten must-haves as testable business requirements. For each one, it shows **where the project plan delivers it** and **what evidence proves it**. It describes *what* must be true. The *how* (tools, design) is in the project plan and the decision records.

> **Note, 24 Dec 2026:** the "monitoring VM" named below was not built. Monitoring runs inside each cluster instead, so it also works when the PC is off: [ARD-010](ard/ARD-010-monitoring-in-cluster.md). The requirements themselves have not changed.

---

## 1. The business problem

CityCare is a clinic-management product. Patients book appointments, front-desk staff manage visits and invoices, and doctors record consultations. The developers built it as seven services, and it works, but **only on a laptop, with Docker Compose**.

| Today, the clinic has… | …and this is what it costs them |
|---|---|
| No servers and no environments | No patient or staff member outside the office can use CityCare |
| Manual builds and deployments | Every release is slow, risky and depends on one person |
| No monitoring or alerts | Patients and staff find the problems first |
| No backups and no recovery plan | One bad day could lose every booking, medical file and invoice |
| No documentation | Nobody else can run or fix the system |

**Goal:** within 20 working days, CityCare runs for real users on AWS. It has a test copy, safe automatic releases, monitoring, protected data, a daily business report and a known, low bill. Another engineer can run it all from the documents.

---

## 2. Stakeholders and users

| Who | Interest | How they use the platform |
|---|---|---|
| **Client (clinic owner)**, represented by the engineering lead | A product real users can rely on; cost and risk under control | Approves checkpoints and every release to PROD (through me); signs off at handover |
| **Patients** | Book and manage appointments; see their invoices | CityCare web app (role `patient`) |
| **Receptionists** | Run the front desk: bookings, check-in, billing | CityCare web app (role `receptionist`) |
| **Doctors** | See their schedule; record consultations | CityCare web app (role `doctor`) |
| **Clinic administrator** | Manage doctors and users | CityCare web app (role `admin`) |
| **Clinic management** | Know how the business is doing | Daily business report: bookings, no-shows, revenue, unpaid invoices |
| **Operating engineer** (after handover) | Run, fix and rebuild the platform without me | Runbook, Recovery Plan, Technical Specification, decision records |
| **DevOps engineer** (me) | Deliver and prove all ten must-haves | Everything above |

---

## 3. Scope

### 3.1 In scope

- A **DEV** environment on a virtual machine on my computer, and a **PROD** environment on AWS. Both are built only from code.
- All **7 services** and the **3 data stores** (MySQL, MongoDB, RabbitMQ) running in containers on Kubernetes (k3s).
- One **release pipeline** from a commit to PROD, with tests, security scans, approval and rollback.
- **Monitoring**, alerts and an agreed service level.
- **Backups**, a proven restore and failure drills.
- **Security hardening** of secrets, access and network exposure.
- A **daily data flow** into a business report.
- **Cost** tracking and control.
- **Handover documents.**

### 3.2 Out of scope

- **New application features.** They earn nothing for the client (handbook §1.3). Changes to the application are limited to what the platform needs: health and readiness endpoints, metrics, logs, secrets read from the environment, and data-export fields.
- High availability across several servers. The AWS guideline allows **one** server.
- A custom domain name or paid certificates. Nothing is paid outside the assigned AWS budget.

### 3.3 Constraints

| Constraint | Source |
|---|---|
| One AWS region; one `t3a.medium` server with gp3 storage ≤ 30 GB; no NAT gateway, Elastic IP or load balancer | AWS guideline §2 |
| Every AWS resource is created from code, tagged with 5 tags, and named `trainee-<id>-citycare-…`; every IAM role carries the trainee permissions boundary | AWS guideline §2–4 |
| Only the AWS services the guideline lists | AWS guideline §4 |
| The server stops every evening and starts every working morning, and the platform comes back healthy by itself | AWS guideline §5 |
| Databricks Free Edition: push, don't pull; small daily quota | Data guideline §2 |
| 20 working days, one engineer; everything on AWS is destroyed at handover | Handbook §1.3 |

---

## 4. Business requirements

Each must-have is written as requirements that can be tested (BR-*n*.*m*). Each requirement shows where the plan delivers it and how it is proven.

### BR-01 · A live system and a test copy (must-have 1 · Checkpoint 2)

> *"PROD runs on AWS in the account we give you. DEV runs on a virtual machine on your own computer, so changes are tried there first."*

| ID | Requirement |
|---|---|
| BR-01.1 | CityCare **shall** run in PROD on AWS, reachable by users over the internet on HTTP/HTTPS. |
| BR-01.2 | CityCare **shall** run in DEV on a VM on the engineer's computer, with the same services and the same images as PROD. |
| BR-01.3 | Every change **shall** run in DEV before it can reach PROD. |

**How the plan meets it:**
- DEV on a local VM and PROD on one EC2 node, both running k3s: plan [§3.1](project-plan.md#31-environments).
- The pipeline deploys to DEV first: plan [§5](project-plan.md#5-pipeline-design-jenkinsfile), stages 8–11.
- WBS 2.2.1, 2.2.2, 2.4.2, 2.4.3, 2.5.2.

**Evidence:** both URLs working live, and the pipeline showing the DEV stage before PROD.

### BR-02 · Nothing built by hand (must-have 2 · Checkpoint 2)

> *"Every environment can be destroyed and rebuilt from code, by someone else, from your instructions."*

| ID | Requirement |
|---|---|
| BR-02.1 | Every AWS resource **shall** be created by infrastructure code. Nothing **shall** be created or changed by hand in the console. |
| BR-02.2 | DEV, the monitoring VM and PROD **shall** each be built with **one documented command**. |
| BR-02.3 | PROD **shall** be destroyed and rebuilt from zero, and the rebuild time recorded. |
| BR-02.4 | Another engineer **shall** be able to do the rebuild from the Runbook alone. |

**How the plan meets it:**
- Terraform for AWS, scripted VM provisioning, and Kubernetes manifests in Git: plan [§2](project-plan.md#2-scope-each-must-have-and-how-i-will-prove-it) row 2 and [§3.2](project-plan.md#32-prod-rules-from-the-aws-guideline-built-into-terraform).
- `make up-dev`, `make up-prod` and `make destroy-prod`: WBS 2.5.3.
- Terraform state in S3: WBS 2.4.1.
- WBS 1.1.1, 2.2.1, 2.2.3, 2.4.1–2.4.3, 2.5.1, 2.5.3, 5.1.2.

**Evidence:** PROD destroyed and rebuilt from zero, timed (CP2, and again on 28 Dec); every resource carries the required tags.

### BR-03 · Containers on Kubernetes (must-have 3 · Checkpoint 2)

> *"Every service runs in containers on Kubernetes, in DEV and in PROD."*

| ID | Requirement |
|---|---|
| BR-03.1 | All 7 services **shall** run as containers on Kubernetes in both environments. |
| BR-03.2 | Images **shall** be minimal, built reproducibly, and run as a non-root user. |
| BR-03.3 | The data stores **shall** keep their data when a pod restarts. |
| BR-03.4 | Each service **shall** report when it is alive and ready, and shut down cleanly, so releases drop no requests. |

**How the plan meets it:**
- Images: plan [§4](project-plan.md#4-tool-choices) row "Images"; WBS 2.1.1.
- Health and readiness: WBS 2.1.2.
- Plain manifests for services and StatefulSets for data: WBS 2.3.1–2.3.3.
- WBS 2.5.1, 2.5.2.

**Evidence:** `kubectl get pods` in DEV and PROD; data still there after a pod restart.

### BR-04 · Safe, automatic releases (must-have 4 · Checkpoint 3)

> *"A change to one service reaches PROD without manual steps except our approval: tested, security-checked, and the same build that passed DEV. A bad release can be rolled back without downtime."*

| ID | Requirement |
|---|---|
| BR-04.1 | A commit to one service **shall** build, test and release only that service. |
| BR-04.2 | Every release **shall** pass unit tests, a secret scan and an image vulnerability scan. The release **shall** stop on any secret found, or on any HIGH or CRITICAL vulnerability that has a fix available. |
| BR-04.3 | The only manual step **shall** be the approval before PROD. |
| BR-04.4 | PROD **shall** run the **same image digest** that passed DEV. |
| BR-04.5 | A bad release **shall** be rolled back with **zero failed requests**. |

**How the plan meets it:**
- A pipeline with 12 stages, including the approval gate, the same digest and automatic rollback: plan [§5](project-plan.md#5-pipeline-design-jenkinsfile).
- WBS 3.1.1–3.1.3 (tests), 3.2.1–3.2.5 (pipeline), 5.2.1 (release tag).

**Evidence:** a one-line change reaching PROD; the approval in the pipeline run; a bad release rolled back with zero failed requests (CP3).

### BR-05 · We know before customers do (must-have 5 · Checkpoint 3)

> *"We can see the health of every service, we are alerted when something breaks, and we agree a service level you measure."*

| ID | Requirement |
|---|---|
| BR-05.1 | The health of every service (requests, errors, latency, pods, queue depth) **shall** be visible on dashboards, for DEV and PROD. |
| BR-05.2 | An alert **shall** reach the engineer when a service is down, crash-looping, or when the queue or disk is in trouble. |
| BR-05.3 | Service level: **99.5 % of `/api` requests succeed, and p95 latency < 500 ms**, measured, with burn-rate alerts. |
| BR-05.4 | "PROD is down" **shall** still be reported while the engineer's PC (with the monitoring VM) is off. |

**How the plan meets it:**
- A monitoring VM with dashboards, alerts and logs: plan [§3.3](project-plan.md#33-monitoring-vm-how-it-reaches-prod).
- An AWS backstop (status-check alarm, health probe, email) for when the PC is off.
- WBS 3.3.1–3.3.5, 4.3.3.

**Evidence:** kill a service and receive the alert; the SLO panel; the backstop email with the PC off (CP3).

### BR-06 · Our data is safe and failures do not scare us (must-have 6 · Checkpoint 4)

> *"Backups are taken and a restore is proven; you break parts of the system on purpose and show it recovers. You tell us how long recovery takes and how much data we could lose."*

| ID | Requirement |
|---|---|
| BR-06.1 | MySQL and MongoDB **shall** be backed up every night, automatically, to storage outside the server. |
| BR-06.2 | A restore **shall** be rehearsed, scripted and timed. |
| BR-06.3 | **RPO ≤ 24 h** (nightly backup). **RTO** is measured in the rehearsal and stated in the Recovery Plan. |
| BR-06.4 | Failure drills **shall** prove recovery from: a killed service pod, a killed RabbitMQ, a node restart, and the daily stop and start. |

**How the plan meets it:**
- Nightly dumps to S3, a restore script, drills, and the daily stop and start: plan [§7](project-plan.md#7-backup-and-recovery-must-have-6).
- WBS 4.1.1–4.1.3, 4.5.2.

**Evidence:** a restore timed; RTO and RPO stated; a table of drill results (CP4).

### BR-07 · It is secure (must-have 7 · Checkpoint 4)

> *"No secrets in code or images, only the access each part needs, and nothing public that does not have to be."*

| ID | Requirement |
|---|---|
| BR-07.1 | No secret **shall** be stored in Git or in any image. DEV secrets are generated; PROD secrets live in SSM Parameter Store. |
| BR-07.2 | Each service **shall** use its own database user, limited to its own database. |
| BR-07.3 | Only the frontend **shall** be reachable from the internet, on ports 80/443. There is no SSH port and no open Kubernetes API. |
| BR-07.4 | Pods **shall** run as non-root. Network policies **shall** allow only the traffic each service needs. |
| BR-07.5 | Every AWS role **shall** carry the trainee permissions boundary, with one role per job and only the access it needs. Admin access goes through SSM only. |

**How the plan meets it:**
- Plan [§2](project-plan.md#2-scope-each-must-have-and-how-i-will-prove-it) row 7, [§3.2](project-plan.md#32-prod-rules-from-the-aws-guideline-built-into-terraform) (security group, IAM, secrets).
- Secret scan in the pipeline: [§5](project-plan.md#5-pipeline-design-jenkinsfile), stage 4.
- WBS 1.1.2, 2.3.3, 2.3.4, 2.4.3, 3.2.2, 4.2.1–4.2.3.

**Evidence:** gitleaks clean; a blocked-traffic test; a security-group review (CP4).

### BR-08 · Our business data works for us (must-have 8 · Checkpoint 4)

> *"Every day, data from the application is collected automatically, cleaned and turned into a daily business report we can open. If a run fails or the data looks wrong, we are told, and the job can be run again safely without duplicates. Raw data is kept, so any report can be rebuilt."*

| ID | Requirement |
|---|---|
| BR-08.1 | New and changed appointments and invoices **shall** be exported every working day, automatically, before the server stops. |
| BR-08.2 | Raw exports **shall** be kept in S3 (`<table>/date=YYYY-MM-DD/`), never edited or deleted. |
| BR-08.3 | The data **shall** be cleaned, with names, emails and phone numbers removed, before reporting. |
| BR-08.4 | **Five data checks** (not empty, no duplicates, required fields, values make sense, totals match) **shall** run on every load. A failed check fails the run, leaves the report unchanged, and sends an email. |
| BR-08.5 | Running any day again **shall** give the same numbers (`MERGE` on the business key). Any past day can be re-run. |
| BR-08.6 | The daily report **shall** show bookings, no-shows, revenue and unpaid invoices by doctor and specialty. |

**How the plan meets it:**
- The data flow: extract → S3 raw → push to Databricks → bronze/silver/gold → dashboard: plan [§6](project-plan.md#6-data-flow-must-have-8-data-guideline).
- The data path was tested end to end in week 1 (WBS 1.4.2).
- WBS 1.4.1, 1.4.2, 4.3.1–4.3.3.

**Evidence:** run history for several days; the same day re-run with the same numbers; silver and gold rebuilt from raw; a failure email (CP4).

### BR-09 · The bill is under control (must-have 9 · Checkpoint 4)

> *"You know what it costs now and per month, and you keep it low."*

| ID | Requirement |
|---|---|
| BR-09.1 | The monthly cost **shall** be estimated (≈ $11–12/month) and compared with the actual bill in a Cost Report. |
| BR-09.2 | Every AWS resource **shall** carry the `Owner`, `Project` and `CostCenter` tags, so its cost can be traced. |
| BR-09.3 | The server **shall** stop every evening, and before weekends and holidays, and start automatically on working days. |
| BR-09.4 | Cost **shall** be checked twice a week. Everything on AWS **shall** be destroyed at handover, with proof. |

**How the plan meets it:**
- Cost estimate and how it is kept low: plan [§10](project-plan.md#10-cost-estimate-to-be-checked-in-cost-explorer).
- Scheduled stop and start: plan [§7](project-plan.md#7-backup-and-recovery-must-have-6).
- WBS 1.3.3, 2.4.2, 4.4.1, 4.6.2, 5.3.2.

**Evidence:** the Cost Report (estimate against actual, CP4); proof that nothing billable is left (30 Dec).

### BR-10 · We can run it without you (must-have 10 · Checkpoint 4)

> *"Clear documents let another engineer operate, fix and rebuild the platform."*

| ID | Requirement |
|---|---|
| BR-10.1 | A **Runbook** **shall** cover deploy, roll back, restore, rotate a secret, and the response to each alert. |
| BR-10.2 | A **Recovery Plan** and a **Test Report** **shall** record the backup, restore and drill results. |
| BR-10.3 | A final **Technical Specification** **shall** show the platform as built. Every important choice **shall** have a decision record. |
| BR-10.4 | Every folder in the repository **shall** have a README that says what it holds and how to use it. |

**How the plan meets it:**
- Plan [§2](project-plan.md#2-scope-each-must-have-and-how-i-will-prove-it) row 10, [§11](project-plan.md#11-engineering-standards) (engineering standards).
- WBS 1.1.3, 1.3.1–1.3.5, 1.5.1, 2.6.1, 3.4.1, 4.5.1–4.5.3, 4.6.1, 5.2.2.

**Evidence:** the documents in `Docs/`; a walkthrough that another engineer could follow (CP4).

---

## 5. Traceability matrix

| Must-have | Requirements | Project plan | WBS elements | Checkpoint | Proven by |
|---|---|---|---|---|---|
| 1 · Live system and test copy | BR-01.1–01.3 | §3.1, §5 | 2.2.1, 2.2.2, 2.4.2, 2.4.3, 2.5.2 | CP2 | Both URLs live |
| 2 · Nothing built by hand | BR-02.1–02.4 | §2, §3.2 | 1.1.1, 2.2.1, 2.2.3, 2.4.1–2.4.3, 2.5.1, 2.5.3, 5.1.2 | CP2 | Timed rebuild from zero |
| 3 · Containers on Kubernetes | BR-03.1–03.4 | §3.1, §4 | 2.1.1, 2.1.2, 2.3.1–2.3.3, 2.5.1, 2.5.2 | CP2 | Pods in DEV and PROD |
| 4 · Safe, automatic releases | BR-04.1–04.5 | §5 | 2.1.2, 2.2.3, 3.1.1–3.1.3, 3.2.1–3.2.5, 5.2.1 | CP3 | Change to PROD; zero-failure rollback |
| 5 · Know before customers do | BR-05.1–05.4 | §3.3 | 3.3.1–3.3.5, 4.3.3 | CP3 | Alert received; SLO panel |
| 6 · Data safe, failures not scary | BR-06.1–06.4 | §7 | 4.1.1–4.1.3, 4.5.2 | CP4 | Timed restore; RTO/RPO; drills |
| 7 · Secure | BR-07.1–07.5 | §2, §3.2, §5 | 1.1.2, 2.3.3, 2.3.4, 2.4.3, 3.2.2, 4.2.1–4.2.3 | CP4 | gitleaks; blocked traffic; SG review |
| 8 · Business data works for us | BR-08.1–08.6 | §6 | 1.4.1, 1.4.2, 4.3.1–4.3.3 | CP4 | Run history; rerun; rebuild from raw |
| 9 · Bill under control | BR-09.1–09.4 | §7, §10 | 1.3.3, 2.4.2, 4.4.1, 4.6.2, 5.3.2 | CP4 | Cost Report; destroy proof |
| 10 · Run it without us | BR-10.1–10.4 | §2, §11 | 1.1.3, 1.3.1–1.3.5, 1.5.1, 2.6.1, 3.4.1, 4.5.1–4.5.3, 4.6.1, 5.2.2 | CP4 | Documents + walkthrough |

---

## 6. Handover acceptance criteria

The client signs off at handover (Wed 30 Dec) only if all five conditions hold (handbook §1.4):

| # | Condition | Requirements | Shown by |
|---|---|---|---|
| 1 | CityCare runs in DEV and PROD, built and deployed only through code and pipelines | BR-01, BR-02, BR-03 | Live URLs; the rebuild-from-zero record |
| 2 | A change to one service reaches PROD on its own, tested and security-checked, with no manual step except approval | BR-04 | A live change during the demo (WBS 5.2.4, 5.3.1) |
| 3 | The health of every service is visible, alerts arrive when something breaks, and it can be recovered | BR-05, BR-06 | Dashboards; a live alert; one recovery during the demo |
| 4 | Every must-have is shown working, and another engineer could run the platform from the documents | BR-01 – BR-10 | Checkpoint evidence pages in Redmine; the documents |
| 5 | Every decision can be explained and defended, live | all | Decision records; the final presentation |

---

## 7. Assumptions, dependencies and risks

**Assumptions**
- One engineer works 8 hours per working day. There is no work on 16 Dec or 25 Dec.
- There are no real customers, so a small **data generator** creates realistic daily activity for the report.
- The client accepts one PROD server, as the AWS guideline requires. Availability during a node restart is measured and stated, not designed away.

**Dependencies**
- AWS access with MFA, the assigned region, and the trainee permissions boundary.
- A Databricks Free Edition workspace. It has no service guarantee, so the data path was tested in week 1.
- A private GitHub repository, with the engineering lead as a collaborator.

**Key risks** (the full list with responses is in plan [§9](project-plan.md#9-risks))
- The 4 GB PROD node runs short of memory.
- The monitoring VM is off when the PC is off, so the AWS backstop covers it.
- Week 2 has no slack.
- The AWS guardrails refuse a request (tags, name prefix, boundary, or a service not on the list).

---

## 8. Approval

| Role | Name | Decision | Date |
|---|---|---|---|
| Client (engineering lead) | | Approved / changes requested | Fri 4 Dec 2026 (CP1) |
| DevOps engineer | Prome | Submitted | Fri 4 Dec 2026 |

Changes requested at a checkpoint are logged as new tickets in Redmine, and this document's version is updated.
