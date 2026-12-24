# CityCare HCM: Platform Architecture

> Hospital / clinic management microservices, deployed by one DevOps engineer.
> As built, 24 Dec 2026 (Redmine #661135). DEV runs on a VM on the engineer's PC; PROD runs on a single EC2 node in AWS.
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
      jenkins["Jenkins<br/>gitleaks · test · build · Trivy"]
      k3sdev["k3s DEV<br/>namespaces citycare-dev, monitoring"]
    end
  end

  subgraph AWS["AWS · one region · tagged trainee-&lt;id&gt;"]
    direction TB
    ecr["ECR<br/>1 repo per service<br/>scan on push · immutable tags"]
    ssm["SSM<br/>Parameter Store · Session Manager"]
    subgraph VPC["VPC · 1 public subnet · SG: 80/443 from office addresses only"]
      ec2["EC2 t3a.medium · root disk 20 GB<br/>k3s PROD · namespaces citycare-prod, monitoring"]
      ebs[("EBS data disk 10 GB<br/>survives a rebuild")]
    end
    sched["EventBridge Scheduler<br/>start 09:00 · stop 19:00<br/>Mon–Fri"]
    cw["CloudWatch<br/>EC2 status-check alarm"]
    sns["SNS topic<br/>email"]
    s3["S3<br/>iac-state · backup · data-raw"]
  end

  dbx["Databricks Free Edition<br/>bronze → silver → gold → dashboard"]

  dev -->|git push| gh
  gh -->|poll| jenkins
  jenkins -->|deploy| k3sdev
  jenkins -->|after approval: push image :sha| ecr
  jenkins -.->|deploy with SSM Run Command| ec2
  dev -.->|kubectl, Grafana: SSM tunnel| ec2
  ecr -->|pull, instance role| ec2
  ssm -->|secrets at deploy| ec2
  users --->|HTTP| ec2
  ec2 --- ebs
  ec2 -->|Alertmanager| sns

  ec2 -->|push daily file, Files API| dbx
  dbx -->|job / data check failed| mail

  sched -->|start / stop| ec2
  ec2 -->|health-alert CronJob: app down| sns
  ec2 -->|status checks, free| cw
  cw -->|alarm| sns
  ec2 --->|backups + daily raw export| s3
  sns --> mail
```

The same diagram as a picture, for slides: [architecture-overview.png](architecture-overview.png). It is drawn from the code above, with the real trainee ID; draw it again when that changes.

**How to read it:** solid arrows are normal traffic; dashed arrows are admin access through **SSM**. The server opens that connection outward, so no admin port is open on the internet.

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

  auth -->|sends user events| mq
  mq -->|new user| pat
  appt <-->|sends visit events, gets user events| mq
  bill <-->|sends invoice events, gets completed visits| mq
  mq -->|events that need a message| notif
  notif -->|confirmation + reminder emails| smtp
```

| Service | Language | Port | Data | Talks to |
|---|---|---|---|---|
| frontend | React (nginx) | 80 | none | api-gateway |
| api-gateway | Node.js | 8000 | none | all services |
| auth-service | Node.js | 4001 | MongoDB `hcm_auth` | RabbitMQ (publisher only) |
| patient-service | Node.js | 4002 | MongoDB `hcm_patients` | RabbitMQ (consumer only) |
| appointment-service | Node.js | 4003 | MySQL `hcm_appointments` | auth, patient, RabbitMQ (publisher and consumer) |
| billing-service | Node.js | 4004 | MySQL `hcm_billing` | appointment, RabbitMQ (publisher and consumer) |
| notification-service | Python | 5000 | MongoDB `hcm_notifications` | appointment, RabbitMQ (consumer only), SMTP |

Each service has **its own database and its own database user** with access to that database only. Two storage technologies (document: MongoDB; relational: MySQL) and two languages (JavaScript, Python) meet handbook §3.1.

In PROD, api-gateway and appointment-service scale from 1 to 2 pods when the CPU load is high (`k3s/prod/45-hpa.yaml`).

---

## 3. Release flow: code to PROD

```mermaid
flowchart LR
  push(["merge to main"]) --> poll["Jenkins polls GitHub<br/>finds the changed services"]
  poll --> leaks["gitleaks<br/>secret scan"]
  leaks --> test["Lint + unit tests"]
  test --> build["docker build<br/>tag = git SHA"]
  build --> trivy["Trivy<br/>image scan"]
  trivy --> devdeploy["Deploy to k3s DEV"]
  devdeploy --> smoke["Smoke test DEV"]
  smoke --> approve{"Manual approval<br/>Jenkins input"}
  approve -->|approved| pushecr["Push to ECR<br/>same image, same SHA"]
  pushecr --> prod["SSM Run Command:<br/>deploy.sh on the server<br/>@sha256 digest"]
  prod --> status{"rollout and<br/>smoke test OK?"}
  status -->|yes| done(["Live in PROD"])
  status -->|no| undo["Earlier images put back<br/>no downtime"]
```

- **Same build:** the image is built **once**; DEV and PROD run the same digest (must-have 4).
- **Monitoring:** when `k3s/monitoring/` changes, the same pipeline also updates the monitoring stack, in DEV before the approval and in PROD after it.
- **Zero-downtime:** Deployments use `maxUnavailable: 0`, so a new pod must be Ready before an old one stops; a failed release is undone automatically.
- **Jenkins credentials:** the AWS key belongs to a user that can only assume `role-ci`. It lives in `vagrant/.env` and the Jenkins credential store, never in Git.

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
  subgraph CL["k3s PROD (DEV has the same stack)"]
    apps["Services, databases,<br/>RabbitMQ, node"] -->|metrics| pr["Prometheus<br/>rules + SLO"]
    apps -->|logs| ay["Alloy"] --> lo["Loki"]
    pr --> am["Alertmanager"]
    pr --> gr["Grafana<br/>port-forward only"]
    lo --> gr
    hc["health-alert CronJob<br/>every 5 min"] -->|GET /api/health via Traefik| apps
  end
  sc["EC2 status checks"] --> al["CloudWatch alarm<br/>server down"]
  am --> sns["SNS topic"]
  hc -->|failed twice, 20 s apart| sns
  al --> sns
  dbx["Databricks job failure"] --> inbox(["Engineer's inbox"])
  sns --> inbox
```

| Layer | Watches | Works when the PC is off | Cost |
|---|---|---|---|
| Prometheus, Alertmanager, Loki, Grafana | every service, database, queue and the node; logs; service level; backup and extract jobs | yes | free, about 550 MiB of memory |
| health-alert CronJob | does `/api/health` answer through Traefik? | yes | free |
| CloudWatch alarm | is the EC2 server alive? | yes | free tier |
| Databricks notifications | did the daily report or a data check fail? | yes | free |

In DEV, Alertmanager sends to MailHog instead of SNS. Why monitoring runs in the cluster: [ARD-010](ard/ARD-010-monitoring-in-cluster.md).

Application logs are **not** sent to CloudWatch (ingestion is billed per GB). There is no public probe: only the office addresses may reach the site, so the app is checked from inside the cluster. Known gap: k3s itself down on a healthy server is not reported. Alarms use `treat_missing_data = notBreaching` so the nightly stop does not raise alerts.

---

## 6. Data, backups and the daily report

```mermaid
flowchart LR
  subgraph K["k3s PROD"]
    dbs[("MySQL + MongoDB")]
    bk["CronJob: db-backup, 18:30<br/>mysqldump + mongodump"]
    ex["CronJob: data-extract, 09:30<br/>incremental by updated_at"]
  end
  dbs --> bk
  dbs --> ex
  bk -->|gzip| s3b["S3 backup<br/>14-day expiry"]
  ex -->|table/date=YYYY-MM-DD/| s3r["S3 data-raw<br/>versioned, never deleted"]
  ex -->|same file, Files API| vol["Databricks UC volume"]
  vol --> br["bronze"] --> sv["silver<br/>clean, dedupe, no patient details,<br/>5 data checks"] --> gd["gold"] --> dash["Daily dashboard"]
  sv -->|check failed| alert(["Email alert"])
```

- S3 traffic uses the free **S3 gateway endpoint**; no NAT.
- Re-runs take a **date parameter** and use `MERGE` on the business key, so running a day twice changes nothing.
- Because raw files are kept, silver and gold can be dropped and rebuilt.
- Restore was proven in PROD on 22 Dec 2026: [Recovery Plan](recovery.md) (must-have 6).

---

## 7. Network and access

```mermaid
flowchart TB
  internet(["Internet"])
  subgraph VPC["VPC · 1 AZ · no NAT, no load balancer, no Elastic IP"]
    igw["Internet Gateway"]
    subgraph SUB["Public subnet"]
      sg{{"Security group sg-app<br/>IN: 80, 443 from the office only<br/>OUT: all"}}
      node["EC2 · auto public IPv4 · IMDSv2"]
    end
    s3ep["S3 gateway endpoint"]
  end
  internet --> igw --> sg --> node
  node --> s3ep
  node -->|outbound: SSM, ECR| igw
  admin(["Engineer: Session Manager<br/>Jenkins: Run Command"]) -.->|SSM<br/>no SSH, no 6443| node
```

- **No inbound admin ports.** Shell, `kubectl`, Grafana and the Jenkins deploy all go through SSM, opened outbound by the SSM agent.
- The public IP changes every start (no Elastic IP), so all admin tools find the server by its **name tag** and use the instance ID.
- **Roles:** the node role allows SSM, image pulls, reading `/trainee-<id>/citycare/*`, a few files in the backup bucket, and assuming the job roles `role-backup`, `role-export` and `role-alert`. Each of those can do only its own job. All have the trainee permissions boundary.
- **Inside the cluster,** NetworkPolicies refuse all incoming traffic except the paths the app needs: [Network security](network-security.md).

---

## 8. Daily start / stop

```mermaid
sequenceDiagram
  participant S as EventBridge Scheduler
  participant E as EC2
  participant K as k3s PROD
  participant H as health-alert CronJob
  Note over S,H: Monday to Friday, Asia/Dhaka, not on holidays
  S->>E: 09:00 StartInstances
  E->>K: data disk mounted, k3s starts (systemd)
  K->>K: databases, then services Ready (109 s on 24 Dec 2026)
  loop every 5 min, from 10 min after the start
    H->>K: GET /api/health via Traefik (email when the state changes)
  end
  K->>K: 09:30 data-extract and daily report
  K->>K: 18:30 db-backup
  S->>E: 19:00 StopInstances
  Note over E: stopped: only disks, images and S3 are billed
```

---

## 9. Component reference

| Component | Where | Purpose | Defined in |
|---|---|---|---|
| Jenkins | DEV VM | CI/CD: scan, test, build, deploy, approve | `ci/Jenkinsfile`, `vagrant/provision/50-jenkins.sh` |
| k3s DEV | DEV VM | test copy of the platform | `Vagrantfile`, `k3s/dev/` |
| k3s PROD | EC2 | runs every service | `infra/terraform/prod/user_data.sh.tftpl`, `k3s/prod/` |
| Prometheus, Alertmanager, Loki, Alloy, Grafana | each cluster | dashboards, logs, alerts, service level | `k3s/monitoring/` |
| VPC, subnet, security group, S3 endpoint | AWS | network | `infra/terraform/prod/network.tf` |
| EC2 and roles | AWS | the PROD server and its rights | `infra/terraform/prod/ec2.tf`, `iam.tf` |
| Data disk, ECR, backup and raw buckets, SNS topic | AWS | what survives a rebuild | `infra/terraform/persistent/` |
| Jenkins' AWS user and role | AWS | push images, start the PROD deploy | `infra/terraform/persistent/iam-ci.tf` |
| Terraform state bucket | AWS | state and locking | `infra/terraform/bootstrap/` |
| Parameter Store | AWS | PROD secrets | `infra/scripts/prod-secrets.sh` |
| Schedule and status-check alarm | AWS | stop and start; server-down alert | `infra/terraform/prod/schedule.tf`, `monitoring.tf` |
| health-alert, db-backup, data-extract | k3s PROD | app-down alert, backup, daily export | `k3s/prod/60-`, `70-`, `72-*.yaml` |
| Databricks | SaaS (free) | daily business report | `data/` (Asset Bundle) |

Why each part was chosen: [Technical Specification](technical-specification.md) and the [decision records](ard/README.md).
