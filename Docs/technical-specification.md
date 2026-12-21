# CityCare DevOps Platform · Technical Specification

**Project:** CityCare, a hospital and clinic management system on microservices, moved onto a DevOps platform  
**Owner:** Prome  
**Version:** v1, 7 Dec 2026 (the final version is WBS 4.5.3)  
**Related:** [BRD](brd.md) · [Project Plan](project-plan.md) · [Architecture](architecture.md) · [WBS](wbs.md) · [Architecture Decision Records](ard/README.md)

This document lists every technology in CityCare and answers three questions for each one:

1. **Why was it chosen?**
2. **What does it give us?**
3. **What does it cost us, and how do we handle that?**

[Architecture](architecture.md) shows how the parts connect. This document explains why they are these parts.

---

## Contents

1. [Purpose and constraints](#1-purpose-and-constraints)
2. [Stack at a glance](#2-stack-at-a-glance)
3. [Application stack](#3-application-stack)
4. [Platform stack: each choice and its benefits](#4-platform-stack-each-choice-and-its-benefits)
5. [How the choices work together](#5-how-the-choices-work-together)
6. [Quality goals and what delivers them](#6-quality-goals-and-what-delivers-them)
7. [Known gaps and follow-ups](#7-known-gaps-and-follow-ups)
8. [Related documents](#8-related-documents)

---

## 1. Purpose and constraints

The platform has to meet the client's ten must-haves ([BRD §4](brd.md#4-business-requirements)):

1. A live system and a test copy
2. Nothing built by hand
3. Containers on Kubernetes
4. Safe, automatic releases
5. We know about problems before customers do
6. Our data is safe, and failures do not scare us
7. It is secure
8. Our business data works for us
9. The bill is under control
10. We can run it without the engineer

These constraints shaped every choice below. They come from the AWS guideline, the data guideline and the handbook:

| Constraint | Effect on the choices |
|---|---|
| One AWS region and **one `t3a.medium` (2 vCPU, 4 GB)** with gp3 ≤ 30 GB | Everything must be light: a small Kubernetes, small images, and monitoring kept off the node |
| No NAT gateway, Elastic IP or load balancer | One public subnet; Traefik on the node; a changing public IP |
| Only the AWS services on the guideline's list | No DynamoDB (state locking in S3), no AWS Budgets (Cost Explorer instead), no EKS |
| Every resource created from code, tagged with 5 tags, named `trainee-<id>-citycare-…`, every IAM role with the permissions boundary | Terraform with `default_tags`; one naming rule |
| The server stops every evening and starts every working morning | The platform must heal itself at start, and nothing may depend on a fixed IP |
| Databricks Free Edition: **push, don't pull**, small daily quota | Databricks never reads S3; the platform pushes files to a Volume |
| One engineer, 20 working days; everything on AWS is destroyed at handover | Prefer simple tools that are fully explainable over powerful ones that need extra setup |

---

## 2. Stack at a glance

| Layer | Technology | Version (from the repository) |
|---|---|---|
| Frontend | React + Vite, served by nginx | `node:22-alpine` build stage, `nginx:1.27-alpine` runtime |
| API gateway and 4 business services | Node.js + Express | `node:22-alpine3.21` build, `alpine:3.21` runtime |
| Notification service | Python + FastAPI + Uvicorn | `python:3.12-alpine`, FastAPI 0.115.6 |
| Relational data | MySQL | 8.4 |
| Document data | MongoDB | 7 |
| Messaging | RabbitMQ | 3.13 (management) |
| Email in DEV | MailHog | v1.0.1 |
| Containers | Docker, multi-stage Alpine builds, tini, non-root user | — |
| Kubernetes | k3s (DEV and PROD) with Traefik ingress | — |
| Manifests | Plain Kubernetes YAML in `k3s/<env>/` | — |
| Infrastructure as code | Terraform | ≥ 1.10, AWS provider ~> 6.0 |
| Server setup | EC2 `user_data` (PROD), Vagrant shell provisioning (VMs) | — |
| CI/CD | Jenkins, one Jenkinsfile, in the DEV VM | — |
| Image registry | Amazon ECR | — |
| Secrets | Generated in DEV; AWS SSM Parameter Store in PROD | — |
| Security scanning | Trivy, gitleaks | — |
| Monitoring | Prometheus, Grafana, Alertmanager, Loki (monitoring VM); CloudWatch alarm + in-cluster health-alert CronJob + SNS (backstop) | — |
| Backups | CronJob with `mysqldump` and `mongodump` → S3 (PROD only) | — |
| Data platform | S3 raw → Databricks Free Edition (Unity Catalog Volume, Asset Bundles, Delta) | Databricks CLI ≥ 1.0 |
| Cost control | EventBridge Scheduler stop/start, Cost Explorer, Infracost | — |

---

## 3. Application stack

The application came from the client. Its services, languages and databases were **kept, not rewritten**, because new features earn no marks (handbook §1.3). Each service has its own decision record in [`ard/`](ard/README.md). This section explains why the stack is also a good fit to **operate**.

| Part | Technology | Why it fits | Benefit for operations | Record |
|---|---|---|---|---|
| API gateway | Node.js + Express, `http-proxy-middleware`, `express-rate-limit` | One public door to the backend: routes, rate limits and hides internal APIs | Only one service is reachable from the frontend; abuse is limited in one place | [ARD-001](ard/ARD-001-api-gateway.md) |
| Auth service | Node.js + Express + MongoDB, JWT, bcrypt | Accounts and roles; issues signed tokens | Other services check a token instead of calling auth on every request | [ARD-002](ard/ARD-002-auth-service.md) |
| Patient service | Node.js + Express + MongoDB | One document per patient file, which changes shape often | No schema migrations when a medical field is added | [ARD-003](ard/ARD-003-patient-service.md) |
| Appointment service | Node.js + Express + MySQL | Schedules need row locks so a slot cannot be booked twice | Consistent data; also the main source for the daily report | [ARD-004](ard/ARD-004-appointment-service.md) |
| Billing service | Node.js + Express + MySQL | Invoices and payments need transactions | Money is never half-written; the second source for the report | [ARD-005](ard/ARD-005-billing-service.md) |
| Notification service | Python + FastAPI + MongoDB, `pika` consumer | Background email, inbox and reminders | Runs independently: if email is slow, bookings are not | [ARD-006](ard/ARD-006-notification-service.md) |
| Frontend | React + Vite, built to static files, served by nginx | No Node.js needed at runtime | A tiny, fast image; nginx also proxies `/api/` to the gateway | [ARD-007](ard/ARD-007-frontend.md) |
| Messaging | RabbitMQ topic exchange | Services publish events instead of calling each other for background work | A service can be down for a while without losing emails or reminders | [ARD-008](ard/ARD-008-messaging-rabbitmq.md) |

**Benefits of the application's shape for the platform:**

- **Two languages, two storage types** (JavaScript and Python; MySQL and MongoDB) meet handbook §3.1 and show that the pipeline handles more than one toolchain.
- **One database per service, each with its own database user**, which can reach only its own database. A leaked password exposes one database, not all of them (must-have 7).
- **Every service exposes `/health`.** Kubernetes probes, smoke tests and the health-alert CronJob all reuse it.
- **Stateless services.** Only the three data stores keep state, so the seven app Deployments can be restarted, scaled or rolled back freely.

---

## 4. Platform stack: each choice and its benefits

Each choice is described the same way: what we chose, what else we considered, why, the benefits, and the trade-offs.

### 4.1 Container images: multi-stage Alpine, non-root, tini

| | |
|---|---|
| **Decision** | Multi-stage builds. The build stage installs dependencies; the runtime stage is plain `alpine:3.21` (Node) or `python:3.12-alpine`, with **no npm or pip**, running as **user 10001**, with **tini** as PID 1 |
| **Alternatives** | Distroless images; full Debian images; single-stage images |
| **Why** | The PROD node has 4 GB of memory and 30 GB of disk, and every image is scanned for CVEs. Fewer packages mean fewer findings and faster pulls |
| **Benefits** | Small images that pull fast after each morning start · fewer CVEs for Trivy to report · a container escape lands as an unprivileged user · tini forwards SIGTERM, so pods stop in seconds during rollouts instead of waiting for the kill timeout |
| **Trade-offs** | Alpine uses musl, so the build and runtime stages must use the **same Alpine release** (pinned with `ALPINE_VERSION`). A shell is kept for debugging, which distroless would remove |

### 4.2 Kubernetes: k3s in DEV and PROD

| | |
|---|---|
| **Decision** | **k3s**, the same distribution in both environments |
| **Alternatives** | Amazon EKS; kind; minikube; full kubeadm |
| **Why** | k3s is a single binary that runs a full, certified Kubernetes in about 500 MB. EKS costs about $73 a month for the control plane alone and breaks the one-node rule. kind and minikube are for laptops, not servers |
| **Benefits** | Fits the 4 GB node with room for the app · **identical behaviour in DEV and PROD** (same manifests, same Traefik, same storage class) · built-in Traefik ingress, local-path storage and containerd, so there is nothing extra to install · starts by itself through systemd after each morning boot |
| **Trade-offs** | One node means no high availability: if the node dies, the site is down until it restarts. This is accepted by the guideline and covered by the backups, drills and alerts below |

### 4.3 Manifests: plain Kubernetes YAML

| | |
|---|---|
| **Decision** | Plain YAML files in `k3s/dev/` and `k3s/prod/`, numbered in apply order (`00-namespace` … `50-network-policies`), applied by `deploy.sh` |
| **Alternatives** | Helm charts; Kustomize; Argo CD (GitOps) |
| **Why** | Seven services and three data stores fit easily in plain files. A template layer would add a tool to learn and debug without solving a real problem here |
| **Benefits** | **Every line can be read and explained** at the handover · what is in Git is exactly what runs · `kubectl diff` and `kubectl apply` work directly · nothing extra runs on the small node (Argo CD alone needs several hundred MB) |
| **Trade-offs** | DEV and PROD files repeat some content. The differences (namespace, image source, resources) are kept small and listed in each folder's README |

### 4.4 Infrastructure as code and server setup: Terraform, `user_data`, Vagrant

| | |
|---|---|
| **Decision** | **Terraform** creates every AWS resource (network, EC2, IAM, ECR, S3, SSM names, scheduler, alarms). k3s is installed on PROD by the **EC2 `user_data`** script, and on the local VMs by **Vagrant shell provisioning**. There is **no Ansible** |
| **Alternatives** | CloudFormation; Pulumi; Terraform + Ansible |
| **Why** | Terraform is the most widely used tool for this, shows a **plan before every change**, and can destroy everything cleanly at handover. Installing k3s is one command, so a configuration-management tool would add a second language and an SSH or SSM transport without adding value |
| **Benefits** | Must-have 2 is met with one tool per layer · `default_tags` puts the 5 required tags on **every** resource automatically · the naming rule is defined once (`local.prefix`) · `terraform destroy` removes everything, which the handover requires · a new PROD node configures itself at first boot, so rebuilding from zero is one command (`make up-prod`) |
| **Trade-offs** | State is local today (`infra/terraform/persistent`). It moves to S3 with **S3-native locking** (`use_lockfile`, Terraform ≥ 1.10) in WBS 2.4.1, which avoids DynamoDB, a service not on the guideline's list. `user_data` runs only at first boot, so changes to it mean replacing the instance, which is fast and is exactly what the rebuild drill proves |

The data bucket lives in a separate **persistent** stack (`infra/terraform/persistent`). Destroying and rebuilding PROD then does not touch the raw data, which must be kept forever (data guideline §1).

### 4.5 Environments: DEV on a local VM, PROD on one EC2, monitoring separate

| | |
|---|---|
| **Decision** | DEV on a Vagrant VM on the engineer's PC (k3s in WSL until the VM exists); PROD on one EC2 `t3a.medium`; a second VM for monitoring |
| **Alternatives** | DEV also in AWS; monitoring inside each cluster |
| **Why** | DEV in AWS would double the bill. Monitoring inside PROD would take memory from the app on a 4 GB node |
| **Benefits** | DEV costs nothing · DEV and PROD run the **same images and the same manifests**, so "works in DEV" means something · one Grafana shows both environments · monitoring keeps working while PROD is being rebuilt |
| **Trade-offs** | The monitoring VM is off when the PC is off. A small AWS backstop covers this (§4.11) |

### 4.6 CI/CD: Jenkins with one Jenkinsfile

| | |
|---|---|
| **Decision** | Jenkins in the DEV VM, configured as code, with **one Jenkinsfile**: test → gitleaks → build (tag = commit SHA) → Trivy → push to ECR → deploy DEV → smoke test → **manual approval** → deploy PROD (same digest) → smoke test → automatic rollback on failure |
| **Alternatives** | GitHub Actions; GitLab CI |
| **Why** | Jenkins runs next to DEV at no cost and can reach both clusters directly. The `input` step is a real approval gate. It polls GitHub, because the VM accepts no inbound webhooks |
| **Benefits** | **Build once, deploy the same digest everywhere** (must-have 4): PROD runs exactly what was tested in DEV · only changed services are rebuilt (`changeset`) · a vulnerable image or leaked secret stops the release before it reaches any environment · rolling updates with `maxUnavailable: 0` give **zero-downtime** releases · a failed rollout is undone automatically with `kubectl rollout undo` |
| **Trade-offs** | Jenkins is one more server to look after, and it is down when the PC is off. Releases happen only during working hours, so this is acceptable |

### 4.7 Image registry: Amazon ECR

| | |
|---|---|
| **Decision** | One private ECR repository per service, **immutable tags**, scan on push, lifecycle rule keeping the last 10 images |
| **Alternatives** | Docker Hub; GitHub Container Registry |
| **Why** | On the guideline's list, in the same region as PROD, and controlled by IAM |
| **Benefits** | The PROD node pulls with its **instance role** through the kubelet `ecr-credential-provider`, so there is no pull secret to rotate · immutable tags mean a SHA can never be overwritten · a second, independent CVE scan · storage stays at cents a month |
| **Trade-offs** | Jenkins needs an AWS key to push. It lives only in the Jenkins credential store |

### 4.8 Secrets: generated in DEV, SSM Parameter Store in PROD

| | |
|---|---|
| **Decision** | DEV: `k3s/dev/deploy.sh` generates missing Secrets with `openssl rand` and pipes them to `kubectl`. PROD: **SSM Parameter Store** SecureString values under `/trainee-<id>/citycare/*`, read at deploy time with the instance role |
| **Alternatives** | HashiCorp Vault; Sealed Secrets; AWS Secrets Manager |
| **Why** | The guideline names Parameter Store. Standard-tier SecureString with the `aws/ssm` key is free, while Secrets Manager costs $0.40 per secret per month. Vault would need its own server |
| **Benefits** | **No secret value in Git, images or Jenkins logs.** Git holds only names and `*.example` files · secrets are never written to disk or put on a command line · one Kubernetes Secret per consumer, so a pod receives only what it needs · the Databricks token also lives here and is read by the extract job, never printed |
| **Trade-offs** | Database passwords are fixed when a volume is first created, so a Secret and its volume must be kept or deleted together. `deploy.sh` keeps existing Secrets for this reason |

### 4.9 Security scanning: Trivy and gitleaks

| | |
|---|---|
| **Decision** | **gitleaks** scans every commit for secrets. **Trivy** scans images and dependencies, and fails the build on **HIGH or CRITICAL findings that have a fix** |
| **Alternatives** | Snyk; Grype |
| **Why** | Both are free single binaries, run offline in Jenkins, and return a non-zero exit code that can stop the pipeline |
| **Benefits** | A secret or a fixable vulnerability never reaches DEV or PROD · results are kept with each build as evidence for must-have 7 |
| **Trade-offs** | Base-image CVEs with no fix would block every build, so they are allowed only through a documented `.trivyignore` with an expiry date |

### 4.10 Network and access: no open admin ports

| | |
|---|---|
| **Decision** | One VPC, one public subnet in one AZ. The security group opens **only 80 and 443**. Admin access, `kubectl` and monitoring go through **SSM Session Manager** by instance ID. S3 traffic uses a free **S3 gateway endpoint**. IMDSv2 is required |
| **Alternatives** | SSH with a bastion host; a NAT gateway with private subnets; a load balancer |
| **Why** | The guideline forbids NAT, Elastic IPs and load balancers. SSM needs no inbound port and no SSH key |
| **Benefits** | **No SSH (22) and no Kubernetes API (6443) on the internet** · every admin session is logged by AWS · no keys to lose or rotate · S3 traffic is free and never crosses the internet |
| **Trade-offs** | The public IP changes at every start. The site is reached at `<ip>.sslip.io` (`make prod-url` prints it), and every tool uses the instance ID instead of the IP |

### 4.11 Monitoring and alerting

| | |
|---|---|
| **Decision** | **Prometheus, Grafana, Alertmanager and Loki** from upstream plain manifests on the monitoring VM. PROD runs only a Prometheus agent and Promtail, which send data through an **SSM tunnel**. A **backstop in AWS**: a CloudWatch alarm on EC2 status checks, and an in-cluster **health-alert CronJob** that calls `/api/health` through Traefik every 5 minutes, both sending email through **SNS**. The CronJob replaced a Lambda probe (8 Dec 2026): ingress is limited to the office IP while building, so a public probe can't reach the site |
| **Alternatives** | kube-prometheus-stack inside each cluster; CloudWatch only |
| **Why** | The full stack would take about 1 GB on the 4 GB PROD node. CloudWatch Logs is billed per GB ingested |
| **Benefits** | Dashboards, a service level (SLO) and alerts for **both** environments in one place (must-have 5) · no metrics port is open on PROD · application logs cost nothing · "site down" is still reported when the PC is off · everything in AWS stays inside the free tier |
| **Trade-offs** | Two alerting paths to maintain. Alarms use `treat_missing_data = notBreaching`, so the nightly stop does not raise false alarms. k3s itself down on a healthy server isn't reported while the PC is off (the CronJob can't run) |

### 4.12 Backup and recovery

| | |
|---|---|
| **Decision** | A nightly Kubernetes CronJob runs `mysqldump` and `mongodump` and writes compressed files to the S3 backup bucket, which expires them after 14 days. It runs at 18:30 on working days, before the 19:00 stop, as read-only database users and `role-backup` (only `db/` in the bucket). PROD only: DEV data is seed data. Restore is a script, rehearsed and timed |
| **Alternatives** | EBS snapshots; AWS Backup |
| **Why** | Logical dumps can be restored into a fresh database on any machine, including after a full rebuild. Snapshots restore only the whole disk |
| **Benefits** | Proven restore with a measured **RTO and RPO** (must-have 6) · no new image (the database images hold the dump tools) · the lifecycle rule keeps cost flat |
| **Trade-offs** | Data written between the last backup and a failure can be lost (RPO up to one day). This is stated, measured and accepted for this project |

### 4.13 Data platform: S3 raw → Databricks

| | |
|---|---|
| **Decision** | A daily extract job exports **new and changed** appointments and invoices for one date as JSON lines, writes them to `s3://trainee-<id>-citycare-s3-data-raw/<table>/date=YYYY-MM-DD/` (**write-once**), and pushes the same file to a **Unity Catalog Volume** with the Databricks Files API. A **Databricks Asset Bundle** (`data/databricks.yml`) defines the schema, Volume and job: bronze → silver (clean, deduplicate, mask personal data, 5 checks) → gold → dashboard |
| **Alternatives** | Athena over S3; a pandas report on the cluster |
| **Why** | The data guideline requires Databricks. Free Edition cannot read S3, so the platform pushes |
| **Benefits** | **Raw data is kept forever and never edited**: S3 refuses to overwrite (`--if-none-match`), the Volume refuses too (`overwrite=false`), and versioning is on, so silver and gold can always be rebuilt · the job takes a **`date` parameter** and uses `MERGE`, so a rerun or backfill gives the same numbers · the job, schema and Volume are code, deployed with `databricks bundle deploy` · personal data is dropped before anything is displayed · the extract proves itself: it checks that S3 and the Volume hold exactly the exported bytes and writes an evidence table |
| **Trade-offs** | Free Edition has a small daily quota, so there is one small job a day. Invoices have no `updated_at` yet, so they are selected by created or paid date (follow-up in WBS 4.3.1) |

The data path was tested end to end on 7 Dec 2026 (Redmine #660008): 3 appointments and 1 invoice were exported, stored in S3 and the Volume, and read back by the job with the same counts. See `data/scripts/extract.sh` and `data/src/path_test.py`.

### 4.14 Cost control

| | |
|---|---|
| **Decision** | **EventBridge Scheduler** starts the EC2 at 08:30 and stops it at 18:00 on working days, calling the EC2 API directly. `cpu_credits = "unlimited"` (was `standard` until 21 Dec 2026, see Trade-offs). Lifecycle rules on ECR and S3. Costs are checked twice a week in **Cost Explorer**, and Terraform changes are priced with **Infracost** |
| **Alternatives** | Running 24/7; AWS Budgets alarms |
| **Why** | The server is needed only during working hours. AWS Budgets is not on the guideline's list |
| **Benefits** | About **$13–16 a month instead of about $40** · a price is seen before a change is applied · the daily restart doubles as a self-healing test |
| **Trade-offs** | The platform must come back healthy by itself every morning, so every workload is a Deployment or StatefulSet with probes, and data is on persistent volumes. **CPU credits:** the steady load (k3s, 3 databases, 7 services, monitoring) is above the t3a.medium baseline of 20 %. In `standard` mode the credits ran out on 21 Dec 2026, and AWS held the node at 20 % CPU: deploys crawled and SSM sessions timed out. `unlimited` removes the throttle; CPU above the baseline is billed (≈ $0.05 per vCPU-hour, a few dollars a month) and checked in Cost Explorer |

---

## 5. How the choices work together

1. **Commit.** The engineer pushes to a `feature/RM-<ticket>-…` branch and merges to `main` through a pull request.
2. **Build and check.** Jenkins polls GitHub. It tests only the changed services, runs gitleaks, builds one image tagged with the commit SHA, and scans it with Trivy.
3. **Store.** The image goes to ECR, where its tag can never be overwritten.
4. **Test copy.** Jenkins deploys that digest to k3s DEV and runs the smoke tests.
5. **Approve.** The engineer approves in Jenkins.
6. **Release.** Jenkins, as the CI role `trainee-<id>-citycare-role-ci`, runs the PROD deploy **on the node** through SSM Run Command and rolls the **same digest** out with zero downtime. If the rollout or the smoke test fails, it is undone.
7. **Watch.** Prometheus, Loki and Grafana watch both environments. The CloudWatch alarm, the health-alert CronJob and SNS watch PROD even when the PC is off.
8. **Protect.** Nightly backups go to S3. Secrets stay in Parameter Store. Only ports 80 and 443 are open.
9. **Learn from the data.** Each day's changes go to S3 raw and the Databricks Volume, and become the daily business report.
10. **Save.** The server stops every evening and on weekends, and everything is destroyed with Terraform at handover.

---

## 6. Quality goals and what delivers them

| Goal | Delivered by | Must-have |
|---|---|---|
| Reproducible: nothing built by hand | Terraform, `user_data`, Vagrant, `k3s/<env>/` manifests, `deploy.sh`, Asset Bundles | 2 |
| Same code in test and live | Build once, SHA tags, immutable ECR tags, deploy by digest | 1, 4 |
| Zero-downtime releases with rollback | Rolling updates with `maxUnavailable: 0`, readiness probes, `rollout undo` | 4 |
| Problems seen before customers | Prometheus, Grafana, Alertmanager, Loki; CloudWatch alarm + health-alert CronJob + SNS backstop | 5 |
| Recoverable | Nightly dumps to S3, scripted and timed restore, failure drills, self-healing after each start | 6 |
| Secure | No secrets in Git, SSM Parameter Store, one database user per service, non-root images, NetworkPolicies, ports 80/443 only, SSM instead of SSH, Trivy, gitleaks, IAM permissions boundary | 7 |
| Business data | S3 raw (write-once) → Volume → bronze/silver/gold, `MERGE`, data checks, failure email | 8 |
| Low cost | Scheduled stop/start, no NAT/LB/EIP, free-tier services, lifecycle rules, Cost Explorer, Infracost | 9 |
| Operable by someone else | Plain manifests, one Jenkinsfile, READMEs per folder, Runbook, Recovery Plan, ADRs | 10 |

---

## 7. Known gaps and follow-ups

| Gap | Impact | Plan |
|---|---|---|
| One PROD node, no high availability | Node failure means downtime until it restarts | Accepted by the guideline; covered by alerts, backups and drills |
| The public IP changes at every start | The URL and TLS certificate change daily | `<ip>.sslip.io` printed by `make prod-url`; certificate re-issued at start; tools use the instance ID |
| Terraform state is local | Only one machine can apply | Move to S3 with `use_lockfile` (WBS 2.4.1) |
| Invoices have no `updated_at` | Changes to an invoice after it is paid are not picked up | Add the column (WBS 4.3.1) |
| `project-plan.md` and `wbs.md` still mention Ansible | Older wording; Ansible was dropped on 4 Dec 2026 | Update those documents to match this specification |
| Monitoring VM is off when the PC is off | Detailed alerts stop | The AWS backstop still reports "node down" and "site down" |

---

## 8. Related documents

- [Business Requirements (BRD)](brd.md): the ten must-haves and constraints
- [Project Plan](project-plan.md): scope, milestones, risks, cost estimate
- [Architecture](architecture.md): diagrams of every flow
- [Work Breakdown Structure](wbs.md): tasks and dates
- [Architecture Decision Records](ard/README.md): one record per service and for messaging
- Folder READMEs: [`k3s/dev/README.md`](../k3s/dev/README.md)
