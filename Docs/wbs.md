# CityCare DevOps Platform · Work Breakdown Structure (WBS)

**Project:** CityCare, a microservices healthcare app moved onto a DevOps platform (DEV on a local k3s VM, PROD on AWS)  
**Period:** Tue 1 Dec to Wed 30 Dec 2026 (20 working days; no work on Wed 16 Dec and Fri 25 Dec)  
**Size:** 5 weekly work packages (Epics), 24 deliverables (Stories), 72 tasks, about 142 estimated hours  
**Owner:** Prome  
**Version:** v2, 3 Dec 2026

The WBS is organised the way the client asks the Redmine plan to be: one Epic per week, each ending at a checkpoint, broken into Stories and Tasks. The codes here match the WBS column in `CityCare_Redmine_Weekly_Tasks_and_WBS.xlsx`, so each Redmine ticket traces back to one WBS element.

**Changes in v2 (3 Dec 2026)**

- **Delivery flow is Docker → k3s → Jenkinsfile.** Helm and Argo CD are dropped. CityCare is deployed from plain Kubernetes manifests (`k3s/dev`, `k3s/prod`) with `kubectl`, first by script and then from Jenkins.
- **Jenkins replaces GitHub Actions.**
  - **Where it runs:** in the DEV Vagrant VM, set up as code. It polls GitHub, because the VM can't receive webhooks.
  - **How it reaches PROD:** the k3s API, through an SSM port-forward.
  - Two tasks change: 2.2.3 is new, and 3.2 is rewritten.
- **No Helm for third-party tools either.** Monitoring is installed from upstream plain manifests (3.3.2, +1 h).
- **Secrets:** Sealed Secrets is dropped.
  - DEV secrets are generated on the cluster by `k3s/dev/deploy.sh`.
  - PROD secrets live in SSM Parameter Store and are read at deploy time (2.3.4).
- **Started early:** the `k3s/dev` manifests were started on 3 Dec, ahead of 2.3.1 and 2.3.2. Until the VM exists, they run on k3s in WSL.

## 1. WBS diagram

![CityCare WBS diagram](CityCare_WBS_diagram.png)

## 2. Summary by work package

| WBS | Work package | Dates | Checkpoint | Stories | Tasks | Est. hours |
|---|---|---|---|---:|---:|---:|
| 1 | Week 1 · Plan approved | Wed 2 Dec – Fri 4 Dec | CP1 · Fri 4 Dec | 5 | 15 | 23 |
| 2 | Week 2 · Platform live | Mon 7 Dec – Fri 11 Dec | CP2 · Fri 11 Dec | 6 | 17 | 40 |
| 3 | Week 3 · Safe changes, visible health | Mon 14 Dec – Fri 18 Dec | CP3 · Fri 18 Dec | 4 | 15 | 31.5 |
| 4 | Week 4 · Ready for handover | Mon 21 Dec – Thu 24 Dec | CP4 · Thu 24 Dec | 6 | 15 | 30.5 |
| 5 | Week 5 · Release and handover | Mon 28 Dec – Wed 30 Dec | Final · Wed 30 Dec | 3 | 10 | 17 |
| | **Total** | | | **24** | **72** | **142** |

Estimates assume 8 working hours a day. Week 2 is fully booked (40 of 40 hours), so it has no slack.

## 3. Hierarchy

```text
0  CityCare DevOps Platform  (142 h)
├── 1  Week 1 · Plan approved  (23 h)
│   ├── 1.1  Repository and Redmine set up  (5 h)
│   │   ├── 1.1.1  Create private GitHub repo; first commit = application code only
│   │   ├── 1.1.2  Add .gitignore, .dockerignore and .env.example (placeholders only)
│   │   ├── 1.1.3  Set up Redmine project, trackers, versions and import this plan
│   │   └── 1.1.4  Add my row to the application selection sheet
│   ├── 1.2  Application running on my machine  (2.5 h)
│   │   ├── 1.2.1  Run CityCare with Docker Compose and smoke-test every service
│   │   └── 1.2.2  Capture local demo evidence (screenshots)
│   ├── 1.3  Planning documents  (11 h)
│   │   ├── 1.3.1  Write Business Requirements Document (BRD)
│   │   ├── 1.3.2  Finalise Work Breakdown Structure (WBS)
│   │   ├── 1.3.3  Write Project Plan
│   │   ├── 1.3.4  Write Technical Specification v1
│   │   └── 1.3.5  Write first decision records (ADR 0001–0009)
│   ├── 1.4  Data path test  (2.5 h)
│   │   ├── 1.4.1  Create Databricks account
│   │   └── 1.4.2  Test data path once: sample appointments/invoices into Databricks
│   └── 1.5  Checkpoint 1  (2 h)
│       ├── 1.5.1  Prepare Checkpoint 1 evidence page in Redmine
│       └── 1.5.2  Checkpoint 1 review with client
├── 2  Week 2 · Platform live  (40 h)
│   ├── 2.1  Container images ready for Kubernetes  (4.5 h)
│   │   ├── 2.1.1  Harden Dockerfiles
│   │   └── 2.1.2  Add /ready endpoints and graceful SIGTERM shutdown
│   ├── 2.2  DEV environment on local VM  (8 h)
│   │   ├── 2.2.1  Vagrantfile and Ansible playbook installing k3s
│   │   ├── 2.2.2  Install MinIO and MailHog in DEV
│   │   └── 2.2.3  Jenkins in the DEV VM, as code
│   ├── 2.3  Kubernetes manifests for CityCare  (12 h)
│   │   ├── 2.3.1  Manifests for 7 app services (k3s/dev)
│   │   ├── 2.3.2  StatefulSets for MySQL, MongoDB and RabbitMQ
│   │   ├── 2.3.3  k3s/prod variant and frontend-only Ingress
│   │   └── 2.3.4  Secrets out of code: generated in DEV, SSM Parameter Store in PROD
│   ├── 2.4  PROD on AWS with Terraform  (8.5 h)
│   │   ├── 2.4.1  Terraform bootstrap: S3 remote state and DynamoDB lock
│   │   ├── 2.4.2  Terraform: VPC, subnets, security groups, IAM, ECR, S3 buckets
│   │   └── 2.4.3  Terraform + Ansible: EC2 node(s) running k3s
│   ├── 2.5  Deploy to DEV and PROD  (5.5 h)
│   │   ├── 2.5.1  deploy.sh per environment (kubectl apply; PROD through SSM port-forward)
│   │   ├── 2.5.2  Push images to ECR and deploy CityCare to DEV and PROD
│   │   └── 2.5.3  Makefile: up-dev, up-prod, destroy-prod; rebuild-from-zero test
│   └── 2.6  Checkpoint 2  (1.5 h)
│       ├── 2.6.1  Prepare Checkpoint 2 evidence page in Redmine
│       └── 2.6.2  Checkpoint 2 review with client
├── 3  Week 3 · Safe changes, visible health  (31.5 h)
│   ├── 3.1  Tests and lint  (7 h)
│   │   ├── 3.1.1  ESLint and node:test unit tests for Node services
│   │   ├── 3.1.2  ruff and pytest for notification-service
│   │   └── 3.1.3  API smoke test script
│   ├── 3.2  CI/CD pipeline (Jenkinsfile)  (10.5 h)
│   │   ├── 3.2.1  Jenkinsfile with a stage per service (changeset filter): lint, test, build
│   │   ├── 3.2.2  Security checks: Trivy image/dependency scan and gitleaks
│   │   ├── 3.2.3  Push to ECR by commit SHA and deploy to DEV from Jenkins
│   │   ├── 3.2.4  Promote the same digest to PROD after Jenkins input approval
│   │   └── 3.2.5  Roll back a bad release without downtime
│   ├── 3.3  Observability  (12.5 h)
│   │   ├── 3.3.1  Add /metrics and JSON logs with request id
│   │   ├── 3.3.2  Deploy kube-prometheus and Loki/Promtail from plain manifests
│   │   ├── 3.3.3  Grafana dashboards per service
│   │   ├── 3.3.4  Alert rules and Alertmanager routing; prove an alert fires
│   │   └── 3.3.5  Define and measure the SLO with burn-rate alerts
│   └── 3.4  Checkpoint 3  (1.5 h)
│       ├── 3.4.1  Prepare Checkpoint 3 evidence page in Redmine
│       └── 3.4.2  Checkpoint 3 review with client
├── 4  Week 4 · Ready for handover  (30.5 h)
│   ├── 4.1  Backups and recovery  (8 h)
│   │   ├── 4.1.1  Backup CronJobs: mysqldump and mongodump to S3
│   │   ├── 4.1.2  Restore script and rehearsal; state RTO and RPO
│   │   └── 4.1.3  Failure drills: kill pod, RabbitMQ, drain node
│   ├── 4.2  Security hardening  (6.5 h)
│   │   ├── 4.2.1  Least-privilege DB users
│   │   ├── 4.2.2  NetworkPolicies, securityContext and ServiceAccounts
│   │   └── 4.2.3  TLS with cert-manager, CORS origin, SSM access only
│   ├── 4.3  Daily data flow and business report  (7 h)
│   │   ├── 4.3.1  Read-only MySQL user and daily extract CronJob to S3 raw/date=
│   │   ├── 4.3.2  Databricks job: clean, validate and build the daily business report
│   │   └── 4.3.3  Alert on pipeline failure; prove reruns don't duplicate
│   ├── 4.4  Cost known and kept low  (2 h)
│   │   └── 4.4.1  Cost Report: estimate vs actual, Infracost, scale-down schedule
│   ├── 4.5  Handover documents  (5.5 h)
│   │   ├── 4.5.1  Operations Runbook
│   │   ├── 4.5.2  Recovery Plan and Test Report
│   │   └── 4.5.3  Final Technical Specification and ADR index
│   └── 4.6  Checkpoint 4  (1.5 h)
│       ├── 4.6.1  Prepare Checkpoint 4 evidence page in Redmine
│       └── 4.6.2  Checkpoint 4 review with client; stop servers before Christmas
└── 5  Week 5 · Release and handover  (17 h)
    ├── 5.1  Feature freeze (Mon 28 Dec)  (6 h)
    │   ├── 5.1.1  Fix issues raised at Checkpoint 4 and clean up
    │   └── 5.1.2  Rebuild-from-zero dry run of PROD
    ├── 5.2  Final freeze (Tue 29 Dec)  (7.5 h)
    │   ├── 5.2.1  Tag the final release
    │   ├── 5.2.2  Write the release declaration
    │   ├── 5.2.3  Prepare slides (max 8)
    │   └── 5.2.4  Rehearse the live demo
    └── 5.3  Final presentation and close-out (Wed 30 Dec)  (3.5 h)
        ├── 5.3.1  Final presentation (about 20 minutes)
        ├── 5.3.2  Destroy AWS resources and post proof nothing billable is left
        ├── 5.3.3  Write reflection
        └── 5.3.4  Close all tickets and complete time logs
```

## 4. WBS dictionary

Each task lists its dates, estimate, priority, the client must-have it serves (handbook section 4) and what counts as done.

### 1  Week 1 · Plan approved

Repository, Redmine, app running locally, planning documents and data path test.  
**Dates:** Wed 2 Dec – Fri 4 Dec · **Checkpoint:** CP1 · Fri 4 Dec · **Estimate:** 23 h

#### 1.1  Repository and Redmine set up (5 h)

Kickoff deliverables (Tue 1 Dec), catching up on Wed 2 Dec.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 1.1.1 | **Create private GitHub repo; first commit = application code only**<br>Push HCM/ as the first commit, with nothing else added. Note the code source/licence in README. | Wed 2 Dec | 1.5 | Urgent | 2 | Repo link; first commit contains only app code |
| 1.1.2 | **Add .gitignore, .dockerignore and .env.example (placeholders only)**<br>Second commit. Excludes node_modules, .env and build output. .env.example has placeholder values only. | Wed 2 Dec | 1 | High | 7 | Files in repo, no real secrets |
| 1.1.3 | **Set up Redmine project, trackers, versions and import this plan**<br>Trackers Epic/Story/Task; one version per checkpoint; import this sheet. | Wed 2 Dec | 2 | Urgent | 10 | Redmine project shows 5 epics with stories and tasks |
| 1.1.4 | **Add my row to the application selection sheet**<br>CityCare: microservices healthcare app (5 services + gateway + React). | Wed 2 Dec | 0.5 | High | – | Row filled in |

#### 1.2  Application running on my machine (2.5 h)

Must be shown at Checkpoint 1.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 1.2.1 | **Run CityCare with Docker Compose and smoke-test every service**<br>docker compose up; log in with seed users; book an appointment; create an invoice; check the email in MailHog. | Wed 2 Dec | 2 | Urgent | – | All /health endpoints return 200 |
| 1.2.2 | **Capture local demo evidence (screenshots)**<br>Screenshots of login, appointments, billing and MailHog for the Redmine evidence page. | Thu 3 Dec | 0.5 | Normal | – | Screenshots attached in Redmine |

#### 1.3  Planning documents (11 h)

BRD, WBS, Project Plan, Technical Specification v1 and first decision records.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 1.3.1 | **Write Business Requirements Document (BRD)**<br>Problem, users, scope, the 10 must-haves as requirements, acceptance criteria. | Wed 2 Dec – Thu 3 Dec | 2 | Urgent | 10 | BRD in docs/ and linked in Redmine |
| 1.3.2 | **Finalise Work Breakdown Structure (WBS)**<br>Use the WBS sheet and diagram in this workbook. | Thu 3 Dec | 1 | Urgent | 10 | WBS in docs/ |
| 1.3.3 | **Write Project Plan**<br>Scope, how each must-have is proven, timeline, risks, cost estimate, branching and versioning rules. | Thu 3 Dec | 3 | Urgent | 9, 10 | docs/plan.md |
| 1.3.4 | **Write Technical Specification v1**<br>Target architecture (DEV VM with k3s, PROD k3s on EC2), tool choices, environments, data flow. | Thu 3 Dec – Fri 4 Dec | 3 | Urgent | 10 | docs/tech-spec.md v1 |
| 1.3.5 | **Write first decision records (ADR 0001–0009)**<br>DB in-cluster, Vagrant+Ansible, k3s, plain Kubernetes manifests (no Helm), Jenkins in the DEV VM, ECR, generated secrets (DEV) + SSM Parameter Store (PROD), MinIO, Prometheus+Loki from plain manifests. | Fri 4 Dec | 2 | High | 10 | docs/adr/ committed |

#### 1.4  Data path test (2.5 h)

Databricks account created and the data path tested once.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 1.4.1 | **Create Databricks account**<br>Free/community edition; record the workspace URL. | Thu 3 Dec | 0.5 | High | 8 | Login works |
| 1.4.2 | **Test data path once: sample appointments/invoices into Databricks**<br>Export sample rows from MySQL to CSV, upload, read in a notebook. | Fri 4 Dec | 2 | High | 8 | Notebook screenshot with rows read |

#### 1.5  Checkpoint 1 (2 h)

Plan approved.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 1.5.1 | **Prepare Checkpoint 1 evidence page in Redmine**<br>Short wiki page with links to repo, documents, Redmine plan and screenshots. | Fri 4 Dec | 1 | Urgent | 10 | Evidence page published |
| 1.5.2 | **Checkpoint 1 review with client**<br>Present plan; log feedback as new tasks. | Fri 4 Dec | 1 | Urgent | – | Plan approved |

### 2  Week 2 · Platform live

DEV on a local VM and PROD on AWS, both built from code, every service on Kubernetes.  
**Dates:** Mon 7 Dec – Fri 11 Dec · **Checkpoint:** CP2 · Fri 11 Dec · **Estimate:** 40 h

#### 2.1  Container images ready for Kubernetes (4.5 h)

Image quality and app changes Kubernetes needs.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 2.1.1 | **Harden Dockerfiles**<br>npm ci, pinned base images, OCI labels, non-root nginx-unprivileged on 8080 for the frontend. | Mon 7 Dec | 2.5 | High | 3 | All images build reproducibly |
| 2.1.2 | **Add /ready endpoints and graceful SIGTERM shutdown**<br>/ready checks DB and RabbitMQ; close HTTP server, DB pool and AMQP channel on SIGTERM. | Mon 7 Dec | 2 | High | 3, 4 | Probes pass; rolling restart drops no requests |

#### 2.2  DEV environment on local VM (8 h)

Vagrant + Ansible + k3s, plus Jenkins, rebuilt with one command.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 2.2.1 | **Vagrantfile and Ansible playbook installing k3s**<br>Single-node VM, fixed IP 192.168.56.10, nip.io hostnames. Until the VM exists, DEV runs on k3s in WSL (`k3s/dev`). | Mon 7 Dec – Tue 8 Dec | 4 | Urgent | 1, 2 | vagrant up gives a working k3s node |
| 2.2.2 | **Install MinIO and MailHog in DEV**<br>Supporting services for backups and email. | Tue 8 Dec | 1 | High | 1 | Pods running in DEV |
| 2.2.3 | **Jenkins in the DEV VM, as code**<br>Ansible installs Docker and Jenkins with JCasC and a plugin list. AWS/ECR credentials and the DEV and PROD kubeconfigs live in the Jenkins credential store, never in Git. Polls GitHub (the VM takes no inbound webhooks). | Tue 8 Dec | 3 | Urgent | 2, 4 | Jenkins comes up configured after vagrant up |

#### 2.3  Kubernetes manifests for CityCare (12 h)

Plain manifests (no Helm): `k3s/dev` and `k3s/prod`, applied with kubectl.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 2.3.1 | **Manifests for 7 app services (k3s/dev)**<br>Deployments, Services, ConfigMaps, probes on /live and /health, resources, HPA for gateway and appointment-service. Started 3 Dec. | Tue 8 Dec – Wed 9 Dec | 4 | Urgent | 3 | kubectl apply succeeds; pods Ready in DEV |
| 2.3.2 | **StatefulSets for MySQL, MongoDB and RabbitMQ**<br>PVCs, one DB and user per service (created by init scripts), RabbitMQ Prometheus plugin enabled. | Wed 9 Dec | 3 | Urgent | 3 | Data survives pod restart |
| 2.3.3 | **k3s/prod variant and frontend-only Ingress**<br>ECR image references and PROD sizing; only the frontend is exposed, everything else ClusterIP. | Wed 9 Dec | 2 | High | 3, 7 | Only Ingress reachable from outside |
| 2.3.4 | **Secrets out of code: generated in DEV, SSM Parameter Store in PROD**<br>Remove fallback secrets from compose, config.py, init.sql and seed.js; services fail fast if missing. DEV secrets generated on the cluster by deploy.sh; PROD secrets read from `/trainee-<id>/citycare/*` at deploy time. | Thu 10 Dec | 3 | Urgent | 7 | gitleaks finds nothing; both environments run with no secret in Git |

#### 2.4  PROD on AWS with Terraform (8.5 h)

Everything tagged and named by the rules.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 2.4.1 | **Terraform bootstrap: S3 remote state and DynamoDB lock**<br>Small separate stack. | Tue 8 Dec | 1.5 | High | 2 | terraform init uses remote state |
| 2.4.2 | **Terraform: VPC, subnets, security groups, IAM, ECR, S3 buckets**<br>Assigned CIDR; required tags on every resource; budget alert. | Thu 10 Dec | 4 | Urgent | 1, 2, 9 | terraform apply clean; tags visible |
| 2.4.3 | **Terraform + Ansible: EC2 node(s) running k3s**<br>Same Ansible role as DEV; SSM instead of open SSH. | Thu 10 Dec – Fri 11 Dec | 3 | Urgent | 1, 2, 7 | kubectl get nodes works on PROD |

#### 2.5  Deploy to DEV and PROD (5.5 h)

Same images, applied with kubectl by script (from Jenkins from week 3).

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 2.5.1 | **deploy.sh per environment (kubectl apply; PROD through SSM port-forward)**<br>Applies `k3s/<env>`; reaches PROD's k3s API (6443) through an SSM port-forward, so no port is opened. | Fri 11 Dec | 2 | Urgent | 2, 3 | One command deploys DEV and PROD |
| 2.5.2 | **Push images to ECR and deploy CityCare to DEV and PROD**<br>Same image tags in both environments. | Fri 11 Dec | 2 | Urgent | 1, 3 | App reachable in DEV and PROD |
| 2.5.3 | **Makefile: up-dev, up-prod, destroy-prod; rebuild-from-zero test**<br>One command per environment. | Fri 11 Dec | 1.5 | High | 2 | Rebuild proven once |

#### 2.6  Checkpoint 2 (1.5 h)

Platform live.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 2.6.1 | **Prepare Checkpoint 2 evidence page in Redmine**<br>Links to Terraform, the manifests, Jenkins, both URLs. | Fri 11 Dec | 1 | Urgent | 10 | Evidence page published |
| 2.6.2 | **Checkpoint 2 review with client**<br> | Fri 11 Dec | 0.5 | Urgent | – | Platform live accepted |

### 3  Week 3 · Safe changes, visible health

Tested, scanned CI/CD with approval and rollback; metrics, dashboards, alerts and an SLO.  
**Dates:** Mon 14 Dec – Fri 18 Dec · **Checkpoint:** CP3 · Fri 18 Dec · **Estimate:** 31.5 h

#### 3.1  Tests and lint (7 h)

Needed for 'tested' in must-have 4.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 3.1.1 | **ESLint and node:test unit tests for Node services**<br>time.js slot generation, invoicing.js maths, auth token signing. | Mon 14 Dec | 4 | Urgent | 4 | npm test passes in CI |
| 3.1.2 | **ruff and pytest for notification-service**<br>Handler dedup keys and mailer. | Mon 14 Dec | 1.5 | High | 4 | pytest passes in CI |
| 3.1.3 | **API smoke test script**<br>register, login, list doctors, /api/health returns 200. | Mon 14 Dec | 1.5 | High | 4 | Script runs after each deploy |

#### 3.2  CI/CD pipeline (Jenkinsfile) (10.5 h)

A change reaches PROD automatically and safely, through one Jenkinsfile in the repo.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 3.2.1 | **Jenkinsfile with a stage per service (changeset filter): lint, test, build**<br>`when { changeset 'services/<svc>/**' }`, so a change to one service builds only that service. | Tue 15 Dec | 3 | Urgent | 4 | Green pipeline per service |
| 3.2.2 | **Security checks: Trivy image/dependency scan and gitleaks**<br>Jenkinsfile stages; fail the build on critical findings. | Tue 15 Dec | 1.5 | Urgent | 4, 7 | Scan results in pipeline |
| 3.2.3 | **Push to ECR by commit SHA and deploy to DEV from Jenkins**<br>`kubectl set image` to the new SHA, then the smoke test (3.1.3). | Tue 15 Dec | 2 | Urgent | 4 | Commit appears in DEV automatically |
| 3.2.4 | **Promote the same digest to PROD after Jenkins input approval**<br>`input` step after the DEV smoke test; deploys over the SSM port-forward. | Thu 17 Dec | 2 | Urgent | 4 | Approved change live in PROD |
| 3.2.5 | **Roll back a bad release without downtime**<br>maxUnavailable 0; `kubectl rollout undo` or re-run the pipeline with the previous SHA; drill recorded. | Thu 17 Dec | 2 | Urgent | 4 | Rollback recorded with zero failed requests |

#### 3.3  Observability (12.5 h)

Every service's health visible, with alerts.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 3.3.1 | **Add /metrics and JSON logs with request id**<br>prom-client in Node, prometheus-fastapi-instrumentator in Python. | Tue 15 Dec | 3 | High | 5 | Metrics scraped by Prometheus |
| 3.3.2 | **Deploy kube-prometheus and Loki/Promtail from plain manifests**<br>Upstream kube-prometheus manifests and Loki single-binary + Promtail, applied with kubectl; same in DEV and PROD; DB and RabbitMQ exporters. | Thu 17 Dec | 4 | Urgent | 5 | Grafana shows all targets up |
| 3.3.3 | **Grafana dashboards per service**<br>Requests, errors, latency, pods, queue depth. | Thu 17 Dec | 2 | High | 5 | Dashboard JSON in Git |
| 3.3.4 | **Alert rules and Alertmanager routing; prove an alert fires**<br>Service down, crash loop, queue depth, disk; email or webhook. | Fri 18 Dec | 2 | Urgent | 5 | Alert received when a service is killed |
| 3.3.5 | **Define and measure the SLO with burn-rate alerts**<br>e.g. 99.5% of /api requests succeed, p95 < 500 ms. | Fri 18 Dec | 1.5 | High | 5 | SLO panel in Grafana |

#### 3.4  Checkpoint 3 (1.5 h)

Safe changes, visible health.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 3.4.1 | **Prepare Checkpoint 3 evidence page in Redmine**<br>Pipeline run links, rollback evidence, dashboards, alert screenshot. | Fri 18 Dec | 1 | Urgent | 10 | Evidence page published |
| 3.4.2 | **Checkpoint 3 review with client**<br> | Fri 18 Dec | 0.5 | Urgent | – | Accepted |

### 4  Week 4 · Ready for handover

Backups and recovery, security, daily data flow and report, cost and handover documents.  
**Dates:** Mon 21 Dec – Thu 24 Dec · **Checkpoint:** CP4 · Thu 24 Dec · **Estimate:** 30.5 h

#### 4.1  Backups and recovery (8 h)

Data protected and failures rehearsed.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 4.1.1 | **Backup CronJobs: mysqldump and mongodump to S3**<br>Lifecycle rules on the bucket. PROD only (DEV data is seed data; MinIO dropped). | Mon 21 Dec | 3 | Urgent | 6 | Backups listed in bucket |
| 4.1.2 | **Restore script and rehearsal; state RTO and RPO**<br>Drop a DB, restore, time it. | Mon 21 Dec | 2.5 | Urgent | 6 | Measured RTO/RPO recorded |
| 4.1.3 | **Failure drills: kill pod, RabbitMQ, drain node**<br>Record recovery time for each. | Tue 22 Dec | 2.5 | High | 6 | Drill results table |

#### 4.2  Security hardening (6.5 h)

No secrets in code, least access, nothing public that need not be.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 4.2.1 | **Least-privilege DB users**<br>One Mongo user per database; MySQL grants scoped to own schema. | Mon 21 Dec | 2 | High | 7 | No service uses root |
| 4.2.2 | **NetworkPolicies, securityContext and ServiceAccounts**<br>Gateway to services only; service to own DB only; no token automount. | Tue 22 Dec | 2.5 | High | 7 | Blocked traffic test passes |
| 4.2.3 | **TLS with cert-manager, CORS origin, SSM access only**<br>Let's Encrypt on nip.io/sslip.io; no SSH from 0.0.0.0/0. | Tue 22 Dec | 2 | Normal | 7 | HTTPS works; SG review |

#### 4.3  Daily data flow and business report (7 h)

Turn the app's data into a simple daily report automatically.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 4.3.1 | **Read-only MySQL user and daily extract CronJob to S3 raw/date=**<br>Appointments and invoices; idempotent by date partition. | Tue 22 Dec – Wed 23 Dec | 3 | Urgent | 8 | Raw files for each day |
| 4.3.2 | **Databricks job: clean, validate and build the daily business report**<br>Bookings, no-shows, revenue, unpaid invoices by doctor/specialty. | Wed 23 Dec | 3 | Urgent | 8 | Report for yesterday produced |
| 4.3.3 | **Alert on pipeline failure; prove reruns don't duplicate**<br>Through Alertmanager or SMTP. | Wed 23 Dec | 1 | High | 5, 8 | Rerun gives identical output |

#### 4.4  Cost known and kept low (2 h)

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 4.4.1 | **Cost Report: estimate vs actual, Infracost, scale-down schedule**<br>AWS Cost Explorer numbers; stop servers before holidays and weekends. | Wed 23 Dec | 2 | High | 9 | Cost Report in docs/ |

#### 4.5  Handover documents (5.5 h)

So someone else can run it without me.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 4.5.1 | **Operations Runbook**<br>Deploy, roll back, restore, rotate a secret, handle each alert. | Wed 23 Dec | 2 | Urgent | 10 | docs/runbook.md |
| 4.5.2 | **Recovery Plan and Test Report**<br>From the backup and drill results. | Thu 24 Dec | 1.5 | Urgent | 6, 10 | docs/recovery.md |
| 4.5.3 | **Final Technical Specification and ADR index**<br>As-built architecture diagram; all decision records. | Thu 24 Dec | 2 | Urgent | 10 | docs/ updated |

#### 4.6  Checkpoint 4 (1.5 h)

Ready for handover.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 4.6.1 | **Prepare Checkpoint 4 evidence page in Redmine**<br>Links to backups, drills, security, report, cost and documents. | Thu 24 Dec | 1 | Urgent | 10 | Evidence page published |
| 4.6.2 | **Checkpoint 4 review with client; stop servers before Christmas**<br> | Thu 24 Dec | 0.5 | Urgent | 9 | Accepted; servers stopped |

### 5  Week 5 · Release and handover

Feature freeze, final release, presentation, clean-up and reflection.  
**Dates:** Mon 28 Dec – Wed 30 Dec · **Checkpoint:** Final · Wed 30 Dec · **Estimate:** 17 h

#### 5.1  Feature freeze (Mon 28 Dec) (6 h)

Only fixes, documents and clean-up from now on.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 5.1.1 | **Fix issues raised at Checkpoint 4 and clean up**<br> | Mon 28 Dec | 4 | High | – | No open bugs |
| 5.1.2 | **Rebuild-from-zero dry run of PROD**<br>destroy then up-prod; time it. | Mon 28 Dec | 2 | High | 2 | Rebuild time recorded |

#### 5.2  Final freeze (Tue 29 Dec) (7.5 h)

Release declaration and slides due.

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 5.2.1 | **Tag the final release**<br>Semantic version tag; images in PROD match the tag. | Tue 29 Dec | 0.5 | Urgent | 4 | Git tag pushed |
| 5.2.2 | **Write the release declaration**<br>What is in PROD, measured results (SLO, RTO, RPO), cost, known issues. | Tue 29 Dec | 2 | Urgent | 10 | Submitted on Redmine |
| 5.2.3 | **Prepare slides (max 8)**<br>Problem, what I built and why, results. | Tue 29 Dec | 3 | Urgent | – | Submitted on Redmine |
| 5.2.4 | **Rehearse the live demo**<br>Change to PROD, health and an alert, one recovery, live destroy. | Tue 29 Dec | 2 | High | – | Demo runs end to end |

#### 5.3  Final presentation and close-out (Wed 30 Dec) (3.5 h)

| WBS | Task | Dates | Hours | Priority | Must-have | Done when |
|---|---|---|---:|---|---|---|
| 5.3.1 | **Final presentation (about 20 minutes)**<br>Platform running before my slot. | Wed 30 Dec | 1 | Immediate | – | Presented |
| 5.3.2 | **Destroy AWS resources and post proof nothing billable is left**<br> | Wed 30 Dec | 1 | Immediate | 9 | Proof posted on Redmine |
| 5.3.3 | **Write reflection**<br>What went well, what I'd change, hardest problem solved. | Wed 30 Dec | 1 | High | – | Reflection posted |
| 5.3.4 | **Close all tickets and complete time logs**<br> | Wed 30 Dec | 0.5 | High | – | Redmine clean |

## 5. Milestones

| Date | Milestone | What the client wants to see |
|---|---|---|
| Tue 1 Dec | Kickoff | Application chosen, private repository with application code only, Redmine project ready |
| Fri 4 Dec | Checkpoint 1 · Plan approved | Application running on my machine, and my plan |
| Fri 11 Dec | Checkpoint 2 · Platform live | Application running in DEV and in PROD, both built from code |
| Wed 16 Dec | No work · Victory Day | Stop servers the day before |
| Fri 18 Dec | Checkpoint 3 · Safe changes, visible health | A change reaching PROD automatically and safely; every service's health visible, with alerts |
| Thu 24 Dec | Checkpoint 4 · Ready for handover | Data protected, failures rehearsed, secured, data flow working, cost known, documents ready |
| Fri 25 Dec | No work · Christmas | Stop servers the day before |
| Mon 28 Dec | Feature freeze | Only fixes, documents and clean-up |
| Tue 29 Dec | Final freeze | Final release tagged; release declaration and slides submitted |
| Wed 30 Dec | Final presentation | Handover meeting, then clean-up and reflection |

## 6. Must-have coverage

| # | Must-have | WBS elements |
|---|---|---|
| 1 | DEV and PROD copies | 2.2.1, 2.2.2, 2.4.2, 2.4.3, 2.5.2 |
| 2 | Everything built from code | 1.1.1, 2.2.1, 2.2.3, 2.4.1, 2.4.2, 2.4.3, 2.5.1, 2.5.3, 5.1.2 |
| 3 | Containers on Kubernetes | 2.1.1, 2.1.2, 2.3.1, 2.3.2, 2.3.3, 2.5.1, 2.5.2 |
| 4 | Automatic, safe, reversible releases | 2.1.2, 2.2.3, 3.1.1, 3.1.2, 3.1.3, 3.2.1, 3.2.2, 3.2.3, 3.2.4, 3.2.5, 5.2.1 |
| 5 | Alerts before users notice | 3.3.1, 3.3.2, 3.3.3, 3.3.4, 3.3.5, 4.3.3 |
| 6 | Backups, restore, recovery | 4.1.1, 4.1.2, 4.1.3, 4.5.2 |
| 7 | Secure | 1.1.2, 2.3.3, 2.3.4, 2.4.3, 3.2.2, 4.2.1, 4.2.2, 4.2.3 |
| 8 | Daily business report | 1.4.1, 1.4.2, 4.3.1, 4.3.2, 4.3.3 |
| 9 | Cost known and low | 1.3.3, 2.4.2, 4.4.1, 4.6.2, 5.3.2 |
| 10 | Clear documents | 1.1.3, 1.3.1, 1.3.2, 1.3.3, 1.3.4, 1.3.5, 1.5.1, 2.6.1, 3.4.1, 4.5.1, 4.5.2, 4.5.3, 4.6.1, 5.2.2 |

## 7. Assumptions

- One person (Prome) does all the work, at 8 hours per working day.
- Kickoff jobs (private repository, Redmine project) start on Wed 2 Dec, because the repository did not exist on 1 Dec.
- Tool choices: Vagrant + Ansible + k3s for DEV, k3s on EC2 with Terraform for PROD, plain Kubernetes manifests (no Helm), Jenkins (one Jenkinsfile) running in the DEV VM, ECR, generated secrets in DEV and SSM Parameter Store in PROD, kube-prometheus + Loki from plain manifests, Databricks for the daily report.
- Servers are stopped before Victory Day (16 Dec), Christmas (25 Dec) and weekends to keep costs down.
