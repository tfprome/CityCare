# CityCare HCM: Platform Architecture

> Hospital / clinic management microservices, deployed by one DevOps engineer.
> DEV runs on VMs on the engineer's PC; PROD runs on a single EC2 node in AWS.
> All AWS resources are created by Terraform and tagged `Owner = trainee-<id>`, named `trainee-<id>-citycare-<type>-<role>`.

Contents:

1. [System overview](#1-system-overview)
2. [Application services](#2-application-services)
3. [Release flow: code to PROD](#3-release-flow-code-to-prod)
4. [Secrets flow](#4-secrets-flow)
5. [Monitoring and alerting](#5-monitoring-and-alerting)
6. [Data, backups and the daily report](#6-data-backups-and-the-daily-report)
7. [Network and access](#7-network-and-access)
8. [Daily start / stop](#8-daily-start--stop)
9. [Component reference](#9-component-reference)

---

## 1. System overview

```mermaid
flowchart LR
  dev(["Engineer"])
  users(["Customers"])
  gh["GitHub<br/>private repo"]
  mail(["Engineer's inbox"])

  subgraph PC["Engineer's PC"]
    direction TB
    subgraph DEVVM["DEV VM"]
      jenkins["Jenkins<br/>build · test · gitleaks · Trivy"]
      k3sdev["k3s DEV<br/>namespace citycare-dev"]
    end
    subgraph MONVM["Monitoring VM"]
      prom["Prometheus"]
      graf["Grafana + Loki"]
    end
  end

  subgraph AWS["AWS · one region · tagged trainee-&lt;id&gt;"]
    direction TB
    ecr["ECR<br/>1 repo per service<br/>scan on push · immutable tags"]
    ssm["SSM<br/>Parameter Store · Session Manager"]
    subgraph VPC["VPC · 1 public subnet · SG: 80/443 from allowed CIDRs (office IP while building)"]
      ec2["EC2 t3a.medium · gp3 30 GB<br/>k3s PROD · namespace citycare-prod"]
    end
    s3["S3<br/>iac-state · backup · data-raw"]
    sched["EventBridge Scheduler<br/>start 08:30 · stop 18:00"]
    cw["CloudWatch<br/>EC2 status-check alarm"]
    sns["SNS topic<br/>email"]
  end

  dbx["Databricks Free Edition<br/>bronze → silver → gold → dashboard"]

  dev -->|git push| gh
  gh -->|poll| jenkins
  jenkins -->|deploy| k3sdev
  jenkins -->|push image :sha| ecr
  jenkins -.->|approved deploy via SSM tunnel| ec2
  ecr -->|pull, instance role| ec2
  ssm -->|secrets at deploy| ec2
  users -->|HTTP/HTTPS| ec2

  k3sdev --> prom
  ec2 -.->|metrics + logs via SSM tunnel| prom
  prom --> graf
  graf -->|alert| sns

  ec2 -->|backups + daily raw export| s3
  ec2 -->|push daily file, Files API| dbx
  dbx -->|job / data check failed| mail

  sched -->|start / stop| ec2
  ec2 -->|health-alert CronJob: app down| sns
  ec2 -->|status checks, free| cw
  cw -->|alarm| sns
  sns --> mail
```

**How to read it:** solid arrows are normal traffic; dashed arrows go through an **SSM tunnel** that the EC2 opens outward, so no admin port is open on the internet.

---

## 2. Application services

The same services run in DEV and PROD, from the **same images**.

```mermaid
flowchart LR
  browser(["Browser"])
  traefik["Traefik ingress"]
  fe["frontend<br/>React + nginx :80"]
  gw["api-gateway<br/>Node :8000"]

  subgraph SVC["Business services"]
    auth["auth-service<br/>Node :4001"]
    pat["patient-service<br/>Node :4002"]
    appt["appointment-service<br/>Node :4003"]
    bill["billing-service<br/>Node :4004"]
    notif["notification-service<br/>Python :5000<br/>reminder job"]
  end

  subgraph DATA["Data stores (StatefulSets + PVC)"]
    mongo[("MongoDB 7<br/>hcm_auth · hcm_patients · hcm_notifications")]
    mysql[("MySQL 8.4<br/>hcm_appointments · hcm_billing")]
    mq[["RabbitMQ 3.13<br/>events"]]
  end

  smtp["SMTP<br/>MailHog"]

  browser --> traefik --> fe --> gw
  gw --> auth & pat & appt & bill & notif
  appt -->|HTTP| auth
  appt -->|HTTP| pat
  bill -->|HTTP| appt
  notif -->|HTTP| appt

  auth --> mongo
  pat --> mongo
  notif --> mongo
  appt --> mysql
  bill --> mysql

  auth & pat & appt & bill -->|publish events| mq
  mq -->|consume, background| notif
  notif -->|confirmation + reminder emails| smtp
```

| Service | Language | Port | Data | Talks to |
|---|---|---|---|---|
| frontend | React (nginx) | 80 | none | api-gateway |
| api-gateway | Node.js | 8000 | none | all services |
| auth-service | Node.js | 4001 | MongoDB `hcm_auth` | RabbitMQ |
| patient-service | Node.js | 4002 | MongoDB `hcm_patients` | RabbitMQ |
| appointment-service | Node.js | 4003 | MySQL `hcm_appointments` | auth, patient, RabbitMQ |
| billing-service | Node.js | 4004 | MySQL `hcm_billing` | appointment, RabbitMQ |
| notification-service | Python | 5000 | MongoDB `hcm_notifications` | appointment, RabbitMQ (consumer), SMTP |

Each service has **its own database and its own database user** with access to that database only. Two storage technologies (document: MongoDB; relational: MySQL) and two languages (JavaScript, Python) meet handbook §3.1.

---

## 3. Release flow: code to PROD

```mermaid
flowchart LR
  push(["git push"]) --> poll["Jenkins polls GitHub"]
  poll --> test["Unit tests"]
  test --> leaks["gitleaks<br/>secret scan"]
  leaks --> build["docker build<br/>tag = git SHA"]
  build --> trivy["Trivy<br/>image scan"]
  trivy --> devdeploy["Deploy to k3s DEV"]
  devdeploy --> smoke["Smoke test DEV"]
  smoke --> pushecr["Push to ECR<br/>same image, same SHA"]
  pushecr --> approve{"Manual approval<br/>Jenkins input"}
  approve -->|approved| prod["SSM tunnel → kubectl set image<br/>@sha256 digest"]
  prod --> status{"rollout status OK?"}
  status -->|yes| done(["Live in PROD"])
  status -->|no| undo["kubectl rollout undo<br/>no downtime"]
```

- **Same build:** the image is built **once**; DEV and PROD run the same digest (must-have 4).
- **Zero-downtime:** Deployments use `maxUnavailable: 0`, so a new pod must be Ready before an old one stops; a failed rollout is undone automatically.
- **Jenkins credentials:** the AWS key used to push to ECR lives only in the Jenkins credential store, never in Git.

---

## 4. Secrets flow

```mermaid
flowchart LR
  subgraph DEVS["DEV"]
    gen["deploy.sh<br/>openssl rand"] -->|create if missing| ksd["Kubernetes Secrets<br/>citycare-dev"]
  end
  subgraph PRODS["PROD"]
    ps["Parameter Store<br/>/trainee-&lt;id&gt;/citycare/*<br/>SecureString"] -->|read with instance role| dep["deploy step"]
    dep -->|kubectl create secret … apply| ksp["Kubernetes Secrets<br/>citycare-prod"]
  end
  ksd -->|envFrom at pod start| pd["DEV pods"]
  ksp -->|envFrom at pod start| pp["PROD pods"]
```

- No secret value is ever in Git, an image, or Jenkins logs. Git holds only **names** (`envFrom: secretRef`) and `*.example` templates.
- **One Secret per consumer:** a pod only receives its own database user and the shared JWT / internal key.
- Database users are created once by init scripts that read passwords from the Secret; the Secret and the database volume must be kept or deleted **together**.

---

## 5. Monitoring and alerting

```mermaid
flowchart LR
  subgraph AWSB["AWS backstop: works with the PC off"]
    sc["EC2 status checks"] --> cw["CloudWatch"]
    cw --> al["Alarm<br/>node down"]
    hc["health-alert CronJob in k3s PROD<br/>every 5 min · role-alert"] -->|GET /api/health via Traefik| app["PROD /api/health"]
    hc -->|3 failures: sns:Publish| sns
  end

  subgraph PCM["Detailed: needs the PC on"]
    pa["Prometheus agent + Promtail<br/>in k3s PROD"] -.->|SSM tunnel| pv["Prometheus + Loki<br/>monitoring VM"]
    kd["k3s DEV"] --> pv
    pv --> gr["Grafana dashboards<br/>+ alert rules"]
  end

  al --> sns["SNS topic"]
  gr --> sns
  dbx["Databricks job failure"] --> inbox(["Engineer's inbox"])
  sns --> inbox
```

| Layer | Watches | Data source | Cost |
|---|---|---|---|
| Grafana / Prometheus / Loki | every service: health, latency, errors, logs, service level | in-cluster exporters, Promtail | free (runs on PC) |
| CloudWatch alarm: node | is the EC2 alive? | AWS basic EC2 metrics (no agent) | free tier |
| health-alert CronJob | does `/api/health` answer through Traefik? (app down) | in-cluster Job every 5 min → SNS (`role-alert`) | free |
| Databricks notifications | did the daily data job or a data check fail? | Databricks job runs | free |

Application logs are **not** sent to CloudWatch (ingestion is billed per GB). There is no public probe (Lambda): ingress is limited to the office IP while building, so the app is checked from inside the cluster (`k3s/prod/60-health-alert.yaml`). Known gap: k3s itself down on a healthy server isn't reported while the PC is off. Alarms use `treat_missing_data = notBreaching` so the nightly stop does not raise alerts.

---

## 6. Data, backups and the daily report

```mermaid
flowchart LR
  subgraph K["k3s PROD"]
    dbs[("MySQL + MongoDB")]
    bk["CronJob: backup<br/>mysqldump + mongodump"]
    ex["CronJob: data-extract<br/>incremental by updated_at"]
  end
  dbs --> bk
  dbs --> ex
  bk -->|gzip| s3b["S3 backup<br/>14-day expiry"]
  ex -->|orders/date=YYYY-MM-DD/| s3r["S3 data-raw<br/>versioned, never deleted"]
  ex -->|same file, Files API| vol["Databricks UC volume"]
  vol --> br["bronze"] --> sv["silver<br/>clean, dedupe, mask PII,<br/>data checks"] --> gd["gold"] --> dash["Daily dashboard"]
  sv -->|check failed| alert(["Email alert"])
```

- S3 traffic uses the free **S3 gateway endpoint**; no NAT.
- Re-runs take a **date parameter** and use `MERGE` on the business key, so running a day twice changes nothing.
- Because raw files are kept, silver and gold can be dropped and rebuilt.
- Restore is proven by restoring a backup from S3 into a fresh database (must-have 6).

---

## 7. Network and access

```mermaid
flowchart TB
  internet(["Internet"])
  subgraph VPC["VPC · 1 AZ · no NAT, no load balancer, no Elastic IP"]
    igw["Internet Gateway"]
    subgraph SUB["Public subnet"]
      sg{{"Security group sg-app<br/>IN: 80, 443 only<br/>OUT: all"}}
      node["EC2 · auto public IPv4 · IMDSv2"]
    end
    s3ep["S3 gateway endpoint"]
  end
  internet --> igw --> sg --> node
  node --> s3ep
  node -->|outbound: SSM, ECR| igw
  admin(["Jenkins / Monitoring VM"]) -.->|SSM Session Manager<br/>no SSH, no 6443| node
```

- **No inbound admin ports.** Shell, `kubectl` and monitoring all go through SSM, opened outbound by the SSM agent.
- The public IP changes every start (no Elastic IP), so all admin tooling uses the **instance ID**.
- The node's IAM role (with the trainee permissions boundary) allows only: SSM core, ECR read, `ssm:GetParameter` on `/trainee-<id>/citycare/*`, and its S3 buckets.

---

## 8. Daily start / stop

```mermaid
sequenceDiagram
  participant S as EventBridge Scheduler
  participant E as EC2
  participant K as k3s PROD
  participant H as health-alert CronJob
  S->>E: 08:30 StartInstances
  E->>K: k3s starts (systemd)
  K->>K: StatefulSets reattach PVCs, pods start
  loop every 5 min, 08:45–17:55
    H->>K: GET /api/health via Traefik (alerts SNS after 3 failures)
  end
  K->>K: CronJobs: backup + data-extract (before stop)
  S->>E: 18:00 StopInstances
  Note over E: stopped: only EBS and S3 storage are billed
```

---

## 9. Component reference

| Component | Where | Purpose | Defined in |
|---|---|---|---|
| Jenkins | DEV VM | CI/CD: test, scan, build, deploy, approve | `ci/Jenkinsfile` |
| k3s DEV | DEV VM | test copy of the platform | `k3s/dev/` |
| Prometheus, Grafana, Loki | Monitoring VM | dashboards, logs, detailed alerts | `monitoring/` |
| VPC, subnet, SG, S3 endpoint | AWS | network | `infra/terraform/prod/network.tf` |
| EC2 + instance role | AWS | the PROD node | `compute.tf`, `iam.tf` |
| ECR | AWS | images, one repo per service | `ecr.tf` |
| S3 (iac-state, backup, data-raw) | AWS | state, backups, raw data | `s3.tf`, `bootstrap/` |
| Parameter Store | AWS | PROD secrets (names in Terraform, values by script) | `ssm.tf` |
| EventBridge, CloudWatch, SNS | AWS | stop/start schedule, status-check alarm, email | `schedule.tf`, `monitoring.tf` |
| health-alert CronJob | k3s PROD | app-down alert to SNS | `k3s/prod/60-health-alert.yaml` |
| k3s PROD | EC2 | runs every service | Ansible over SSM + `k3s/prod/` |
| Databricks | SaaS (free) | daily business report | `data/` (Asset Bundles) |

Paths in the last column are the planned repository layout; update them if the layout changes.
