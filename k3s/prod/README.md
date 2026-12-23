# CityCare on k3s: PROD environment

These are the Kubernetes manifests for running CityCare in PROD: the single k3s node on the EC2 `t3a.medium` built by `infra/terraform/prod`. Everything runs in the namespace `citycare-prod`.

The files mirror `k3s/dev` one for one. The differences are listed in [DEV vs PROD](#dev-vs-prod).

**No secret is stored in this folder or anywhere in git.** The values live in SSM Parameter Store, and `deploy.sh` turns them into Kubernetes Secrets on every run.

## Before the first deploy

Do these once, in order (details in `infra/terraform/README.md`):

1. `infra/terraform/bootstrap` and `infra/terraform/persistent`: `terraform apply`. This creates the ECR repos, the data volume and the SNS topic.
2. `infra/scripts/prod-secrets.sh`: creates the 20 SecureStrings under `/trainee-30256/citycare/`. Run it again after an upgrade: it adds only the missing ones (17 Dec: the two exporter passwords and the Grafana password; 21 Dec: `backup-db-password`; 22 Dec: the five `rabbitmq-<service>-password`; 23 Dec: `extract-db-password`. `deploy.sh` requires them).
3. `infra/terraform/prod`: `terraform apply`. `user_data` installs k3s and mounts the data volume.
4. Push the images to ECR with one commit SHA as the tag. Jenkins does this after approval. By hand:
   ```bash
   aws ecr get-login-password | docker login --username AWS --password-stdin <account>.dkr.ecr.us-east-1.amazonaws.com
   docker tag citycare-hcm-<app>:<sha> <account>.dkr.ecr.us-east-1.amazonaws.com/trainee-30256-citycare-ecr-<app>:<sha>
   docker push <account>.dkr.ecr.us-east-1.amazonaws.com/trainee-30256-citycare-ecr-<app>:<sha>
   ```

You need `aws` v2 with the [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html) and `kubectl`. `terraform` is optional (see [Where the instance and ARNs come from](#where-the-instance-and-arns-come-from)).

**Normal releases go through Jenkins** (`ci/Jenkinsfile`, see `ci/README.md`), which calls this same `deploy.sh`. Run it by hand for the first deploy, or to roll back to a chosen commit. For the timed rebuild drill, see `infra/terraform/README.md` ("Rebuild drill, timed"): `make rebuild-prod` brings back the server and the application with the same images, through `--images`.

## Quick start

```bash
./k3s/prod/deploy.sh --tag <sha>       # first deploy: every service at that commit
```

`deploy.sh` opens an SSM tunnel to the k3s API, downloads the kubeconfig, applies everything, waits for every rollout and prints the URL.

| Command | What it does |
|---|---|
| `./deploy.sh --tag <sha>` | Deploys every service at that commit SHA, by digest. |
| `./deploy.sh --tag <sha> --only <a,b>` | Changes only those services' images (comma list, e.g. `auth-service,frontend`). The others keep theirs (must-have 4: one service on its own). |
| `./deploy.sh --images <file>` | Deploys every service at the digest listed in the file. Used by a rebuild (`infra/scripts/prod-up.sh`). Every deploy saves the current list to `s3://<backup bucket>/ci/runs/current/images.txt`. |
| `./deploy.sh` | Re-applies the manifests and secrets, and keeps the images that are running. A re-run never undoes a release. |
| `./destroy.sh` | Deletes the namespace. **The data is kept** (see [Data](#data)). |

## Where the instance and ARNs come from

`deploy.sh` needs the instance ID, the `role-alert` ARN and the SNS topic ARN. It takes them in this order and prints which source it used:

1. **The environment:** `INSTANCE_ID`, `ALERT_ROLE_ARN`, `SNS_TOPIC_ARN`. `ci/scripts/deploy-prod.sh` sets these.
2. **`terraform output`** in `infra/terraform/prod`, on your PC.
3. **The naming rule**, on the Jenkins VM, which has no Terraform:
   - the instance is the one tagged `Name=trainee-30256-citycare-ec2-app-01`;
   - the role is `arn:aws:iam::<account>:role/trainee-30256-citycare-role-alert`;
   - the topic is `arn:aws:sns:us-east-1:<account>:trainee-30256-citycare-sns-alerts`.

   The AWS guardrails enforce these names, so they always point to the real resources.

The tunnel and kubeconfig code is in `lib/access.sh`. `deploy.sh` and `k3s/monitoring/deploy.sh` both source it. `deploy.sh` reuses an open tunnel and closes only a tunnel it opened itself.

**Jenkins does not use the tunnel.** Its CI role may not open SSM sessions (trainee permissions boundary), so it runs `deploy.sh` **on the node** through SSM Run Command (`node-run.sh`, see `ci/README.md`, "AWS access"). There, `CITYCARE_ON_NODE=1` puts `lib/access.sh` in node mode:
- no tunnel;
- kubectl uses `/etc/rancher/k3s/k3s.yaml`;
- AWS calls use the node role;
- the instance ID and public IP come from the instance metadata.

## Reaching the cluster

No port is open for admin access: the security group lets in only 80/443, and only from `allowed_ingress_cidrs`. The k3s API is reached through SSM Session Manager.

```bash
# terminal 1: keep the tunnel open (16443 locally, so it never clashes with a local k3s on 6443)
aws ssm start-session --target <instance_id> --document-name AWS-StartPortForwardingSession \
  --parameters portNumber=6443,localPortNumber=16443

# terminal 2
export KUBECONFIG=~/.kube/citycare-prod.yaml
kubectl -n citycare-prod get pods
```

`deploy.sh` opens and closes its own tunnel when none is open. It writes the kubeconfig to `~/.kube/citycare-prod.yaml` with mode 0600. Its context is named `citycare-prod`, so it can't be mixed up with DEV.

The kubeconfig is the k3s admin credential. The trainee IAM user may not use SSM Run Command, so the node uploads it itself on every boot (`citycare-kubeconfig-publish.service`, user_data step 5) to `s3://trainee-<id>-citycare-s3-backup1/k3s/kubeconfig.yaml`. That bucket is private and encrypted. `deploy.sh` and Jenkins download it on every run, so a rebuilt node is picked up automatically. Override the location with `KUBECONFIG_S3_URI`.

## Files

| File | Contents |
|---|---|
| `00-namespace.yaml` | Namespace `citycare-prod`. Pod Security `baseline` is enforced and `restricted` is reported as warnings. |
| `lib/access.sh` | Shared helpers: values (env, then Terraform, then the naming rule), SSM tunnel, kubeconfig. Node mode for runs on the node. |
| `node-run.sh` | Runs on the node through SSM Run Command, started by Jenkins: `release` (remember the running images, run `deploy.sh`, roll back on failure), `rollback`, `monitoring`. |
| `05-storage.yaml` | 3 static PersistentVolumes on the EBS data volume: mongo 4 Gi, mysql 4 Gi, rabbitmq 1 Gi. |
| `10-mongo.yaml` | MongoDB 7 (StatefulSet). Its init script creates one `readWrite` user per database. |
| `11-mysql.yaml` | MySQL 8.4 (StatefulSet). Its init script creates one database and one user per service. |
| `12-rabbitmq.yaml` | RabbitMQ 3.13 (StatefulSet). |
| `13-mailhog.yaml` | MailHog: the mail sink (see [Known issues](#known-issues)). |
| `14-db-exporters.yaml` | mysqld-exporter and mongodb-exporter for Prometheus (`k3s/monitoring`). `deploy.sh` creates or updates their read-only `exporter` users on every run. |
| `20`–`24-*.yaml` | The five business services. Each file holds a ConfigMap, a Deployment and a Service. |
| `30-api-gateway.yaml` | API gateway. It has no secrets. |
| `31-frontend.yaml` | nginx serving the React app. It also proxies `/api/` to the gateway. |
| `40-ingress.yaml` | The **only** entry from outside: Traefik → frontend, on the public IP, any hostname. |
| `45-hpa.yaml` | Autoscaling for api-gateway and appointment-service: 1 to 2 pods at 70% CPU. |
| `50-network-policies.yaml` | Denies all traffic by default, then opens one rule for each path the app uses. |
| `60-health-alert.yaml` | CronJob: checks `/api/health` every 5 minutes and emails through SNS when the state changes. |
| `70-db-backup.yaml` | CronJob: `mysqldump` and `mongodump` to S3 at 18:30 on working days (see [Backups](#backups)). `deploy.sh` creates or updates its read-only `backup` users on every run. |
| `72-data-extract.yaml` | CronJob: exports the finished days to S3 raw and Databricks at 09:30 on working days and starts the daily report (`Docs/data-pipeline.md`). `deploy.sh` creates or updates its read-only `extract` user on every run. |
| `failure-drills.sh` | Failure drills, timed: kill a service pod, kill RabbitMQ, drain and reboot the node, stop and start (see [Failure drills](#failure-drills)). |

Images appear in the manifests as `citycare-prod/<app>`. `deploy.sh` replaces that with `…/trainee-30256-citycare-ecr-<app>@sha256:<digest>`. The role and topic ARNs (`ALERT_ROLE_ARN`, `SNS_TOPIC_ARN`, `BACKUP_ROLE_ARN`) are filled in from `terraform output`; `EXPORT_ROLE_ARN` follows the naming rule.

## DEV vs PROD

| | DEV (`k3s/dev`) | PROD (`k3s/prod`) |
|---|---|---|
| Where | Vagrant VM 192.168.56.50 | EC2 t3a.medium, us-east-1 |
| Images | `citycare-hcm-<app>:latest`, imported into k3s | ECR, **by digest**, pulled with the node role |
| Secrets | generated by `deploy.sh` on the cluster | from SSM Parameter Store on every deploy |
| Database storage | k3s `local-path` volumes | static PVs on the persistent EBS volume, `Retain` |
| Replicas | fixed at 1 | api-gateway and appointment-service: HPA 1–2 |
| Health alert | none | `60-health-alert.yaml` → SNS email |
| Backups | none (seed data, recreated by `deploy.sh`) | `70-db-backup.yaml` → S3, every working day |
| Node settings | — | `NODE_ENV=production`; databases get 60 s to shut down |

## How secrets work

`deploy.sh` reads these SSM parameters (all `SecureString`, under `/trainee-30256/citycare/`): `mongo-root-password`, `auth-db-password`, `patient-db-password`, `notification-db-password`, `mysql-root-password`, `appointment-db-password`, `billing-db-password`, `rabbitmq-password`, `jwt-secret`, `internal-api-key`, `mysql-exporter-password`, `mongo-exporter-password`, `backup-db-password`, `extract-db-password` and `rabbitmq-<service>-password` (auth, patient, appointment, billing, notification). It writes them into the same Secrets as DEV: `mongo-admin`, `mysql-admin`, `rabbitmq`, `app-shared`, `db-exporters`, plus `db-backup` and `data-extract` (PROD only), and one Secret per service with only that service's own DB user and its own broker user (see `Docs/least-privilege.md`). `grafana-admin-password` is read by `k3s/monitoring/deploy.sh prod`.

- Values only live in shell variables and pipes. They are never printed, never put on a command line and never written to disk.
- SSM is the source of truth, so the Secrets are rebuilt on every run. A missing parameter stops the deploy.
- **Never change a database password in SSM alone.** The databases on the data volume keep the old one. Change it in the database first, then in SSM, then run `./deploy.sh` and `kubectl -n citycare-prod rollout restart deployment`. The steps are in the Runbook.
- To rotate `jwt-secret` or `internal-api-key`: overwrite the parameter, run `./deploy.sh`, then `kubectl -n citycare-prod rollout restart deployment`. This logs everyone out.

## Data

MongoDB, MySQL and RabbitMQ write to `/var/lib/citycare-data/{mongo,mysql,rabbitmq}`. That is the EBS volume from `infra/terraform/persistent`, mounted by `user_data`. k3s starts only after the mount.

- **Pod restart, node stop and start, `destroy.sh`, and a PROD rebuild all keep the data.** The volumes use `Retain`, so deleting the namespace leaves a `Released` volume. The next `deploy.sh` clears the old claim and the volume binds again.
- The volume sizes are labels only: hostPath does not enforce them. Watch `df -h /var/lib/citycare-data` on the node.
- The data is deleted only at handover, with `terraform destroy` in `persistent/`.

## Releases and rollback

- **Release:** normally Jenkins (`ci/Jenkinsfile`) after approval; by hand `./deploy.sh --tag <sha> [--only <a,b>]`. The Deployments use `maxUnavailable: 0`, so the old pod serves until the new one is Ready.
- **Rollback without downtime:**
  ```bash
  kubectl -n citycare-prod rollout undo deployment/<app>              # back to the previous digest
  ./deploy.sh --tag <previous sha> --only <app>                       # or a chosen commit
  ```
- What is running now: `kubectl -n citycare-prod get deploy -o custom-columns=APP:.metadata.name,IMAGE:.spec.template.spec.containers[0].image`.

## What is reachable

- **From outside:** only `http://<public IP>` (port 80, and 443 with Traefik's self-signed certificate), from `allowed_ingress_cidrs` only. The IP changes at every daily start, because there is no Elastic IP. `deploy.sh` prints it, or run `aws ec2 describe-instances --instance-ids <id> --query 'Reservations[0].Instances[0].PublicIpAddress'`.
- **Inside the cluster:** the same NetworkPolicies as DEV (see `k3s/dev/README.md`).
- **Admin UIs:** use a port-forward. They are never exposed:
  ```bash
  kubectl -n citycare-prod port-forward svc/mailhog 8025:8025
  kubectl -n citycare-prod port-forward svc/rabbitmq 15672:15672
  ```

## Health alert

`60-health-alert.yaml` runs every 5 minutes. It calls `/api/health` through Traefik, the same path a customer uses, and tries twice, 20 s apart. It sends **one** email when the app goes down and one when it is back. The last state is kept in ConfigMap `health-alert-state`.

- AWS access: the pod uses the node role (IMDSv2) only to assume `role-alert`. That role may only `sns:Publish` to the alert topic.
- Its Kubernetes access is limited to get and patch on its own ConfigMap.
- Checks in the first 10 minutes after boot are skipped, so the morning start sends no alert.
- **Test it:** `kubectl -n citycare-prod scale deploy/auth-service --replicas=0`. An email arrives within about 5 minutes. Scale it back to 1 and a "RECOVERED" email follows.
- Logs: `kubectl -n citycare-prod logs job/<latest health-alert job>`. Run one now: `kubectl -n citycare-prod create job --from=cronjob/health-alert health-alert-manual`.

## Backups

`70-db-backup.yaml` dumps both databases at **18:30 Asia/Dhaka, Monday to Friday**, half an hour before the server stops. Nothing is written while it is stopped, so this is the nightly backup: at most one working day of data can be lost (RPO; BR-06.3 asks for ≤ 24 h).

- **What is in each run:** `s3://trainee-30256-citycare-s3-backup1/db/<YYYY-MM-DD>/<HHMMSS>/` holds:
  - `mysql.sql.gz`: `hcm_appointments` and `hcm_billing`, one consistent `--single-transaction` dump;
  - `mongo-<db>.archive.gz`: `hcm_auth`, `hcm_patients` and `hcm_notifications`, one archive each;
  - `SHA256SUMS` and `backup.txt` (times, job, tool versions, sizes).
- **Retention:** the bucket expires files after 14 days.
- **Least privilege:**
  - The dumps run as the database user `backup`. In MySQL it has SELECT, SHOW VIEW, TRIGGER, LOCK TABLES and EVENT on the two app databases, plus SHOW_ROUTINE. In MongoDB it has the built-in `backup` role. It cannot write.
  - The pod uses the node role only to assume `role-backup`, which may read, write and list only under `db/`. The kubeconfig and the CI files in the same bucket are out of its reach.
- **Not in the dumps:** database users and roles. The init scripts and `deploy.sh` create them. A day the server is stopped before 18:30 has no backup.
- **Alert:** `BackupFailed` (warning, `k3s/monitoring/rules/alerts.yaml`) fires 25 minutes after a scheduled run that did not succeed, before the 19:00 stop.
- **Check:**
  ```bash
  kubectl -n citycare-prod get cronjob db-backup                      # LAST SCHEDULE, LAST SUCCESSFUL
  kubectl -n citycare-prod create job --from=cronjob/db-backup db-backup-manual-$(date +%s)   # run one now
  kubectl -n citycare-prod logs job/<name> --all-containers           # dump sizes, then the S3 listing
  aws s3 ls s3://trainee-30256-citycare-s3-backup1/db/ --recursive    # what is stored
  ```
- **Restore:** see #661116 (restore script and rehearsal).

## Failure drills

`failure-drills.sh` breaks one thing on purpose and times how long PROD takes to come back by itself (#661117, BR-06.4). The full guide and the results table are in `Docs/failure-drills.md`.

```bash
./failure-drills.sh pod          # delete a service pod (--app <name>, default appointment-service)
./failure-drills.sh rabbitmq     # delete rabbitmq-0
./failure-drills.sh node         # drain, reboot the instance, uncordon (--no-drain: hard reboot)
./failure-drills.sh stopstart    # stop and start the instance, like the daily schedule
./failure-drills.sh daily        # no fault: time this morning's scheduled start
```

- Run it from your PC, on a weekday before 18:30 and outside pipeline runs. Part of PROD is down during each drill.
- `node` and `stopstart` open their own SSM tunnel, so close yours first.
- The report goes to `reports/failure-drills-<time>.md`.

## Checking it works

```bash
kubectl -n citycare-prod get pods                 # everything Running, READY 1/1
kubectl get pv                                    # the 3 citycare-prod-*-data volumes Bound
curl -s http://<public IP>/api/health             # every service "up"
kubectl -n citycare-prod get hpa                  # targets show CPU %, not <unknown>
```

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| `the SSM tunnel did not open` | The SSM agent is not online yet (wait 2 minutes after a start), or the session-manager-plugin is missing. Check `aws ssm describe-instance-information`. |
| `kubectl cannot reach PROD` after a rebuild | The new node has not uploaded its new kubeconfig yet. Wait ~3 minutes and run again. On the node: `systemctl status citycare-kubeconfig-publish`. |
| `could not download …/k3s/kubeconfig.yaml` | Same cause: the node has not uploaded it yet. The object also expires with the backups if the node stays stopped longer than the backup retention; starting the node uploads it again. |
| `ErrImagePull` / `ImagePullBackOff` | The digest is not in ECR, or the credential provider failed. On the node: `sudo k3s crictl pull <image>`. Then check `/var/log/citycare-user-data.log`. |
| A database pod is `Pending` | Its PV did not bind. Run `kubectl get pv`. A `Released` volume is fixed by running `./deploy.sh` again. A missing directory means the data volume is not mounted: `lsblk` on the node. |
| A service is `0/1` and its logs say "authentication failed" | The SSM password no longer matches the one in the database on the volume. Never regenerate SSM parameters while the data volume exists. Put the old value back, or reset it in the database. |
| `X is not running an ECR image yet` | It is the first deploy, or the namespace was deleted. Run with `--tag <sha>`. |

## Known issues

- **Email stays inside the cluster:** notification-service sends to MailHog. No third-party mail service is allowed, and SES is not on the AWS service list. Read the mails with a port-forward.
- **No HTTPS certificate:** no domain or certificate may be bought, so 443 serves Traefik's self-signed certificate.
- **Frontend runs as root:** this is the stock nginx image, as in DEV. It runs with a read-only filesystem and only the capabilities nginx needs.
- **Egress is not restricted:** only incoming traffic is restricted.
- **Not here yet:** the data-extract CronJob (WBS week 4).
