# CityCare DevOps Platform · Project Plan

**Project:** CityCare, a clinic-management app made of microservices, moved onto a production DevOps platform
**Owner:** Prome · **Period:** Tue 1 Dec – Wed 30 Dec 2026 · **Version:** v1.1, 4 Dec 2026
**Related:** [WBS](wbs.md) (tasks, dates, hours), [decision records](ard/README.md)

> **This is the original plan.** Some parts were built differently. For the system as it is now, read [Architecture](architecture.md) and the [Technical Specification](technical-specification.md).
>
> | Planned here | Built | Why |
> |---|---|---|
> | Separate monitoring VM that reads PROD through an SSM tunnel (§1, §3.1, §3.3, §4, §9) | Prometheus, Alertmanager, Loki and Grafana inside each cluster | [ARD-010](ard/ARD-010-monitoring-in-cluster.md) |
> | Jenkins deploys to PROD through an SSM tunnel (§5) | SSM Run Command; the deploy runs on the server | [ARD-013](ard/ARD-013-jenkins-build-once-run-command.md) |
> | Push to ECR before the DEV deploy (§5) | Push only after the approval; DEV gets the image directly from the Jenkins VM | an image that fails in DEV never reaches ECR: `ci/Jenkinsfile` |
> | Ansible sets up k3s (§1, §2, §3.1, §4) | Vagrant scripts in DEV, EC2 user data in PROD | [ARD-012](ard/ARD-012-terraform-three-stacks.md) |
> | TLS certificate for the `sslip.io` name (§9) | HTTP only, from allowed addresses | [ARD-017](ard/ARD-017-no-tls-certificate.md) |

This plan answers the six questions in handbook §5: what I deliver and how I prove it, the architecture, my tool choices, milestones, risks and cost, and my engineering standards.

---

## 1. What I am building

CityCare runs today only on a laptop, with Docker Compose. I will turn it into a platform:

1. **Minimal, secure container images** for all 7 services.
2. A **DEV** environment on a VM on my own computer, running k3s.
3. A **PROD** environment on AWS: one `t3a.medium` running k3s, created only with Terraform, following the AWS guideline.
4. **One Jenkins pipeline.** Every change is:
   - built, tested and scanned
   - deployed to DEV and smoke-tested
   - promoted to PROD **only if no vulnerability is found**, after **my manual approval**
   - the **same image** in PROD as passed DEV
   - able to be **rolled back** without downtime
5. A separate **monitoring VM** that watches DEV and PROD, with dashboards, an agreed **service level (SLO)** and **alerts**.
6. **Backups** with a proven **restore**, plus failure drills.
7. A **daily data flow**: the day's records go to S3 (raw, kept forever) and are pushed to Databricks. There they are cleaned, checked and turned into a **daily business report**.
8. **Documents** that let another engineer run and rebuild everything.

```text
 developer ──push──▶ GitHub (private) ◀──poll── Jenkins (DEV VM)
                                                 │ build · test · scan
                                                 ▼
                                       ECR (images tagged by commit SHA)
                                       │                         │
                          deploy + smoke test         manual approval, then the same digest
                                       ▼                         ▼
                     DEV: VM on my PC, k3s            PROD: AWS EC2 t3a.medium, k3s
                     (Vagrant + Ansible)               (Terraform + Ansible, SSM only)
                                       ▲                         ▲
                                       └──── Monitoring VM ──────┘
                                  Prometheus · Grafana · Alertmanager · Loki
                                  (PROD reached through an SSM tunnel;
                                   CloudWatch + SNS as a backstop)

 PROD MySQL ─daily extract CronJob─▶ S3 raw/date=YYYY-MM-DD/ ─push─▶ Databricks volume
                                     ─▶ bronze → silver → gold (Delta) ─▶ daily dashboard
```

---

## 2. Scope: each must-have and how I will prove it

| # | Client must-have | What I build | Evidence at the checkpoint |
|---|---|---|---|
| 1 | Live system + test copy | DEV k3s on a local VM; PROD k3s on EC2 | Both URLs working live (CP2) |
| 2 | Nothing built by hand | Vagrant + Ansible (DEV and monitoring VMs), Terraform + Ansible (PROD), manifests in Git, `make up-dev / up-prod / destroy-prod` | Destroy PROD and rebuild it from zero, timed (CP2, again on 28 Dec) |
| 3 | Containers on Kubernetes | Minimal images; plain k3s manifests for all 7 services and the 3 data stores | `kubectl get pods` in DEV and PROD (CP2) |
| 4 | Safe, automatic releases | Jenkinsfile: per-service build, tests, Trivy and gitleaks, DEV deploy and smoke test, approval, same digest to PROD, rollback | A one-line change reaching PROD; a bad release rolled back with zero failed requests (CP3) |
| 5 | Know before customers do | Monitoring VM: Prometheus, Grafana, Alertmanager, Loki; SLO with burn-rate alerts; CloudWatch alarm as a backstop | Kill a service and receive the alert; SLO panel (CP3) |
| 6 | Data safe, failures not scary | Nightly `mysqldump` and `mongodump` to S3; restore script; drills (kill pod, kill RabbitMQ, reboot node) | Restore timed; RTO and RPO stated; drill results table (CP4) |
| 7 | Secure | No secrets in Git or images (generated in DEV, SSM Parameter Store in PROD); per-service DB users; NetworkPolicies; non-root pods; only the frontend exposed; SSM instead of SSH; IAM roles with the permissions boundary | gitleaks clean; blocked-traffic test; security group review (CP4) |
| 8 | Business data works for us | Daily incremental extract → S3 raw → Databricks volume → bronze, silver, gold → dashboard; 5 data checks; `MERGE` on reruns; email on failure | Several days of run history; rerun gives the same numbers; rebuild from raw (CP4) |
| 9 | Bill under control | Tags on every resource; scheduled stop and start; logs kept 7 days; Cost Explorer checked twice a week | Cost Report: estimate versus actual (CP4) |
| 10 | Run it without me | Runbook, Recovery Plan and Test Report, Cost Report, final Technical Specification, ADRs, README per folder | Another engineer could follow them (CP4) |

**Out of scope:** new application features. They earn no marks (handbook §1.3).

---

## 3. Architecture

### 3.1 Environments

| | DEV | PROD | Monitoring |
|---|---|---|---|
| Where | VM on my PC (Vagrant), `192.168.56.10` | AWS EC2 `t3a.medium`, gp3 ≤ 30 GB, in my assigned region | Second VM on my PC (Vagrant), `192.168.56.20` |
| Built by | Vagrant + Ansible | Terraform (network, EC2, IAM, ECR, S3), then Ansible (k3s) | Vagrant + Ansible |
| Runs | k3s, CityCare, MongoDB, MySQL, RabbitMQ, MailHog, **Jenkins** | k3s, CityCare, MongoDB, MySQL, RabbitMQ, node and DB exporters, backup and extract CronJobs | Prometheus, Grafana, Alertmanager, Loki |
| Reached by | the VM's IP, through the Traefik Ingress | the instance's public IP, through Traefik on 80/443 only, at `<ip>.sslip.io`. The IP changes at every start (no Elastic IP), and `make prod-url` prints the current one. Admin access goes through **SSM only**, by instance ID | the VM's IP, Grafana only |

Until the DEV VM exists, DEV runs on the k3s in WSL (`k3s/dev`, working since 3 Dec).

### 3.2 PROD rules from the AWS guideline, built into Terraform

- **Region:** one region only.
- **Tags:** every resource gets five tags through `default_tags`: `Name`, `Owner = trainee-<id>`, `Project = citycare`, `Environment = prod`, `CostCenter = bjit-academy-ysd6-devops-cloud-final-project`.
- **Names:** every name follows `trainee-<id>-citycare-<type>-<role>[-<nn>]`, for example `trainee-<id>-citycare-ec2-app-01` or `trainee-<id>-citycare-s3-data-raw`.
- **Network:** one `t3a.medium` with no NAT gateway, Elastic IP or load balancer. It sits in a public subnet in one AZ, with the default public IP.
  - **Security group:** 80/443 in, and nothing else: no SSH (22) and no k3s API (6443).
  - **S3 traffic:** goes through a free **S3 gateway endpoint**.
  - **SSM and ECR:** reached through the internet gateway. There are no interface endpoints (about $7 per month each).
- **Instance:**
  - **CPU credits:** `cpu_credits = "unlimited"`. Standard mode ran out of credits on 21 Dec 2026 and throttled the node to 20 % CPU, because the steady load is above the t3a.medium baseline. CPU above the baseline is billed; see [Cost](#10-cost-estimate-to-be-checked-in-cost-explorer).
  - **Hardening:** IMDSv2 required; gp3 root volume encrypted, with `delete_on_termination`.
  - **Memory:** a 1–2 GB swapfile as a safety net for the 4 GB node.
  - **Image pulls:** the kubelet `ecr-credential-provider` uses the node role, so there is no pull secret to refresh.
- **IAM:** every IAM role has the permissions boundary `BJIT-ACADEMY-YSD6-DEVOPS-CLOUD-TRAINEES-BOUNDARY`. There are separate roles for the node, backups, the data export and the stop/start scheduler, each with only the access it needs.
- **Secrets:** standard-tier SecureString parameters with the `aws/ssm` key, which cost nothing. Values are written by a script and never kept in Terraform state or Git.
- **State:** Terraform state lives in S3 (`trainee-<id>-citycare-s3-iac-state`) with **S3-native locking** (`use_lockfile`, Terraform ≥ 1.10). There is no DynamoDB table, because DynamoDB is not on the guideline's list of services.
- **Services:** only the services on the guideline's list are used. Anything else (DynamoDB, AWS Budgets, Route 53, NAT, load balancers) may be refused.

### 3.3 Monitoring VM: how it reaches PROD

The monitoring VM is on my PC and PROD is in AWS, and nothing in PROD may be public unless it has to be.

- **No public metrics port.** PROD runs a small in-cluster Prometheus in agent mode with short retention, plus the exporters, and exposes no port to the internet.
- **SSM tunnel.** The monitoring VM keeps an **SSM port-forwarding session** open to PROD (a systemd service) and federates metrics and logs through it. The tunnel uses my IAM credentials and needs no open port.
- **Backstop.** The monitoring VM is off when my PC is off, so two cheap checks send **SNS email** instead. That way "PROD is down" is still reported while the monitoring VM is down.
  - A **CloudWatch alarm** watches the EC2 status checks (the server is dead).
  - A small **health-alert CronJob** in k3s PROD calls `/api/health` through Traefik every 5 minutes. After 3 failures it publishes to SNS with its own role (`role-alert`, assumed from the node role). This replaced a Lambda probe on 8 Dec 2026: ingress is limited to the office IP while building, so a public probe can't reach the site.
  - Both are free. Known gap: k3s itself down on a healthy server isn't reported while the PC is off.

This trade-off is recorded in an ADR.

---

## 4. Tool choices

| Area | Choice | Also considered | Why |
|---|---|---|---|
| Images | Multi-stage Alpine builds, runtime with no npm or pip, non-root user, tini | distroless, full Debian images | Smallest practical images with a shell left for debugging; Trivy finds fewer CVEs |
| Kubernetes | **k3s** in DEV and PROD | kind, minikube, EKS | Fits one 4 GB node; same distribution in both environments; EKS breaks the AWS rules and costs too much |
| Manifests | **Plain YAML** (`k3s/dev`, `k3s/prod`) | Helm, Kustomize | Every line can be explained; no template layer |
| CI/CD | **Jenkins** (one Jenkinsfile), in the DEV VM, configured as code (JCasC) | GitHub Actions, GitLab CI | My choice; runs next to DEV at no cost; `input` step gives the approval gate |
| Registry | **Amazon ECR** | Docker Hub, GHCR | Allowed by the guideline; private; IAM access; scan on push |
| Infrastructure | **Terraform** (+ Ansible for k3s) | CloudFormation, Pulumi | Widely used; plan before apply; state in S3 |
| Secrets | Generated in DEV; **SSM Parameter Store** in PROD | Sealed Secrets, Vault | The guideline names Parameter Store; nothing secret in Git |
| Security scan | **Trivy** (images and dependencies), **gitleaks** (secrets) | Snyk, Grype | Free; one binary each; can fail the build |
| Monitoring | **Prometheus, Grafana, Alertmanager, Loki** on a separate VM | kube-prometheus-stack in each cluster, CloudWatch only | Keeps the 4 GB PROD node for the app; one view of both environments |
| Data | **Databricks Free Edition**, Asset Bundles | Athena, a pandas report | Required by the data guideline |

Each row becomes an ADR (WBS 1.3.5) with the format: problem, options, decision, why, consequences.

---

## 5. Pipeline design (Jenkinsfile)

| # | Stage | What happens | Stops the release when |
|---|---|---|---|
| 1 | Checkout | Jenkins polls GitHub, because the DEV VM takes no inbound webhooks | — |
| 2 | Detect changes | `changeset 'services/<svc>/**'`, so only changed services continue | — |
| 3 | Lint and unit test | ESLint and `node:test`; ruff and pytest, in each Dockerfile's `test` stage ([ARD-009](ard/ARD-009-testing-in-the-pipeline.md)) | any lint error or failing test |
| 4 | Secret scan | gitleaks over the commit | any secret found |
| 5 | Build image | `docker build`, tagged with the **commit SHA** | build fails |
| 6 | Vulnerability scan | Trivy on the image | **HIGH or CRITICAL with a fix available** (the threshold is recorded in an ADR) |
| 7 | Push | to ECR; the image digest is recorded | — |
| 8 | Deploy DEV | `kubectl set image` to that digest; wait for the rollout | rollout fails |
| 9 | Smoke test DEV | `/api/health`, log in, one read-only call per service, 401 without a valid token, 404 on `/api/internal/*` (same test after the PROD deploy) | any check fails |
| 10 | **Approval** | Jenkins `input`: I approve or reject | rejected or timed out |
| 11 | Deploy PROD | **same digest**, through the SSM tunnel (opened by instance ID, which stays the same across stop and start); rolling update with `maxUnavailable: 0` | rollout fails, then automatic `kubectl rollout undo` |
| 12 | Smoke test PROD | same checks as stage 9 | failure triggers a rollback, then an alert |

Images are scanned **before** they reach any environment, so a vulnerable image never runs in DEV either. Rollback is `kubectl rollout undo`, or re-running the pipeline with the previous SHA.

---

## 6. Data flow (must-have 8, data guideline)

| # | Step | Detail |
|---|---|---|
| 1 | Extract | A k3s CronJob in PROD runs daily, during working hours and before the server stops. It exports **new and changed** appointments and invoices by `updated_at`, using a **read-only** MySQL user. It is incremental, not a full snapshot. |
| 2 | Keep raw | Written to `s3://trainee-<id>-citycare-s3-data-raw/<table>/date=YYYY-MM-DD/`. Raw files are **never edited or deleted**. |
| 3 | Push | The same file is uploaded to a Unity Catalog **volume** through the Databricks Files API. Databricks does not read S3. |
| 4 | Clean | Bronze → silver Delta tables: fix types, remove duplicates, **drop or mask names, emails and phones**. Reruns use `MERGE` on the business key, so running a day twice gives the same result. |
| 5 | Check | Five checks: not empty, no duplicates, required fields present, values make sense, totals match the source. Any failure fails the job and leaves the report unchanged. |
| 6 | Report | Gold tables (bookings, no-shows, revenue, unpaid invoices by doctor and specialty) feed an AI/BI dashboard. |
| 7 | Alert | The job emails on failure with the day, the step and the reason. |

The job, tables and dashboard are defined as code (Databricks Asset Bundles). The job takes a `date` parameter, so any past day can be re-run (backfill). The Databricks token is stored in `/trainee-<id>/citycare/databricks-token` in Parameter Store. The export job has its own IAM role, which can only write new files to the raw bucket (`PutObject`, no delete) and read that token. The backup and export CronJobs assume their roles from the node role, because k3s has no IRSA. No access keys are stored on the cluster. A small **data generator** creates realistic daily activity, because there are no real customers.

---

## 7. Backup and recovery (must-have 6)

- **Backups:** a CronJob runs `mysqldump` and `mongodump` at 18:30 on working days, before the 19:00 stop (the nightly backup: nothing is written while the server is stopped), and writes to `trainee-<id>-citycare-s3-backup1/db/`. A lifecycle rule expires backups after 14 days. PROD only: DEV holds seed data that its deploy recreates, so it has no backup and no MinIO.
- **Restore:** a scripted restore, rehearsed by dropping a database and restoring it, timed. I state the **RTO** and **RPO** from the measurements.
- **Failure drills:** delete a service pod, kill RabbitMQ, restart the node, and stop and start the EC2 instance. For each I record the recovery time.
- **Daily stop and start:** the server stops every evening and starts every morning by schedule. **EventBridge Scheduler** calls `ec2:StartInstances` and `ec2:StopInstances` directly, so no Lambda is needed. The platform must come back healthy by itself, and I verify that the next day.

---

## 8. Milestones

| Date | Checkpoint | Ready |
|---|---|---|
| Fri 4 Dec | **CP1 · Plan approved** | App running locally; BRD, WBS, this plan, Tech Spec v1, first ADRs; Redmine plan; **Databricks account created and the data path tested once** |
| Fri 11 Dec | **CP2 · Platform live** | Minimal images; DEV VM and PROD on AWS from code; app running in both; everything tagged and named |
| Fri 18 Dec | **CP3 · Safe changes, visible health** | Jenkins pipeline end to end with approval and rollback; monitoring VM; dashboards; alerts; SLO |
| Thu 24 Dec | **CP4 · Ready for handover** | Backups and restore; drills; security hardening; daily data flow and report; Cost Report; all documents |
| Mon 28 Dec | Feature freeze | Fixes, documents and clean-up only; rebuild-from-zero dry run |
| Tue 29 Dec | Final freeze | Release tagged; release declaration and ≤ 8 slides submitted |
| Wed 30 Dec | Handover | 20-minute live demo; **destroy AWS live**; proof that nothing is left; reflection |

Task-level breakdown: [wbs.md](wbs.md). Before each checkpoint, an evidence page with links goes to Redmine. No work on 16 Dec or 25 Dec; servers are stopped before each of those days and before weekends.

---

## 9. Risks

| Risk | Likelihood / impact | Response |
|---|---|---|
| 4 GB PROD node runs out of memory (3 data stores + 7 services) | High / High | Resource limits on everything; monitoring stack kept off the node; small DB caches; measured in week 2 |
| Monitoring VM is off when my PC is off, so PROD alerts are missed | High / Medium | CloudWatch + SNS backstop for "instance down" and "site down" |
| SSM tunnel to PROD drops | Medium / Medium | systemd restarts it; an alert fires when the PROD target goes missing |
| Laptop runs out of memory with DEV + monitoring VM + Jenkins | Medium / High | DEV 6 GB, monitoring 2 GB; Jenkins with one executor; measure before CP2 |
| Databricks Free Edition quota or outage | Medium / Medium | One small job a day; full path tested in week 1 (CP1) |
| AWS request denied by the guardrails (tags, prefix, boundary) | Medium / Low | Tags and names set once in Terraform; exact error sent to the trainer |
| Week 2 is fully booked (40 of 40 h) | High / High | Start the DEV k3s manifests early (done 3 Dec); cut scope before cutting quality |
| Trivy blocks on an unfixable base-image CVE | Medium / Low | Fail only on fixable HIGH and CRITICAL; documented `.trivyignore` with an expiry |
| A secret leaks | Low / High | gitleaks in the pipeline; rotate at once and report (handbook §10) |
| PROD public IP changes at every start (no Elastic IP), breaking the URL, the TLS certificate and the URL check | High / Medium | `<ip>.sslip.io` hostname printed by `make prod-url`; certificate re-issued after each start; admin access by instance ID through SSM |
| A service not on the guideline's list is refused (DynamoDB, AWS Budgets) | Medium / Low | Use only listed services: S3-native Terraform locking; Cost Explorer instead of Budgets |

---

## 10. Cost (estimate, to be checked in Cost Explorer)

| Item | Assumption | Approx. per month |
|---|---|---|
| EC2 `t3a.medium` | About 9 h per working day (≈ 200 h a month), stopped otherwise | ≈ $7.5 |
| CPU credits (unlimited mode) | CPU above the 20 % baseline: ≈ 0.2–0.4 vCPU × 200 h × $0.05 per vCPU-hour | ≈ $2–4 |
| EBS gp3 30 GB | Billed even while the instance is stopped | ≈ $2.4 |
| Public IPv4 | $0.005 an hour, only while running | ≈ $1 |
| ECR and S3 | A few GB of images and backups, with lifecycle rules | ≈ $0.2–0.3 |
| SSM (Session Manager, standard Parameter Store), EventBridge Scheduler, SNS email, 1 CloudWatch alarm, S3 gateway endpoint | Free, or inside the free tier | $0 |
| **Total** | | **≈ $13–16 per month** (≈ $40 if it ran 24/7; check against my region's prices) |

How I keep it low:
- **Scheduled stop and start.** This is the biggest saving.
- **No paid network extras:** no NAT gateway, load balancer, Elastic IP or interface endpoints.
- **CPU credits watched:** unlimited mode bills only the CPU above the baseline. The surplus is checked in Cost Explorer (EC2 "CPU Credits" usage type). Cutting the steady load (probes, exporters) lowers it.
- **Lifecycle rules on ECR and S3:** keep the last 10 images, and expire backups after 14 days.
- **Logs:** application logs go to Loki on the monitoring VM, not CloudWatch Logs.
- **Cost checks:** Cost Explorer twice a week. Infracost was planned but not used. There is no AWS Budgets or billing alarm, because Budgets is not on the guideline's list and billing alarms exist only in `us-east-1`.
- **Destroying everything at handover.** The [Cost Report](cost-report.md) (WBS 4.4.1) compares this estimate with the actual bill.

---

## 11. Engineering standards

- **Repository:** one private GitHub repository, with the engineering lead added as a collaborator. Layout: `services/`, `frontend/`, `k3s/<env>/`, `infra/terraform/`, `infra/ansible/`, `monitoring/`, `data/`, `Docs/`.
- **Branches:** `main` is always deployable and protected. Work happens on `feature/RM-<ticket>-<short-name>`, merged through a pull request.
- **Commits:** every commit refers to its Redmine ticket, as in `refs #659119 add k3s dev manifests`. Pushed history is never rewritten.
- **Naming:** AWS names follow `trainee-<id>-citycare-<type>-<role>[-<nn>]`. In Kubernetes, the `app.kubernetes.io/name` label is the service name, and a namespace is `citycare-<env>`.
- **Versions:** images are tagged with the **commit SHA**, and PROD runs a recorded **digest**. Releases are tagged `vMAJOR.MINOR.PATCH`, and the final release tag is set on 29 Dec.
- **Decisions:** one ADR per important choice, in `Docs/ard/`.
- **Daily routine:** update the Redmine ticket in the morning; push the code, update the ticket with evidence, log time and stop the servers at the end of the day.
