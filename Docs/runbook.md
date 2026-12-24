# Operations Runbook

Redmine **#661133** · WBS 4.5.1 · must-have 10 ("We can run it without you").
Version 1, 24 Dec 2026. For an engineer who has not worked on CityCare before.

**Something is broken now?** Go to [§7 Alerts](#7-alerts-what-to-do) or [§8 Common problems](#8-common-problems). Data or the server is lost: [Recovery Plan](recovery.md).

1. [What runs where](#1-what-runs-where)
2. [Before you start](#2-before-you-start)
3. [Daily routine](#3-daily-routine)
4. [Release a change](#4-release-a-change)
5. [Roll back](#5-roll-back)
6. [Start, stop and rebuild](#6-start-stop-and-rebuild)
7. [Alerts: what to do](#7-alerts-what-to-do)
8. [Common problems](#8-common-problems)
9. [Backup and restore](#9-backup-and-restore)
10. [Change a password or key](#10-change-a-password-or-key)
11. [Remove everything (handover)](#11-remove-everything-handover)

---

## 1. What runs where

| Part | Where | How to reach it |
|---|---|---|
| PROD | one EC2 server with k3s, `us-east-1`, namespace `citycare-prod` | `http://<public IP>`, from the allowed office addresses only |
| DEV | Vagrant VM on the engineer's PC, namespace `citycare-dev` | `http://192.168.56.50` |
| Jenkins | the same VM | `http://192.168.56.50:8080`, job `citycare` |
| Monitoring | namespace `monitoring` in each cluster | port-forward ([§3](#look-at-grafana)) |
| Images | Amazon ECR, one repository per service | AWS CLI |
| PROD secrets | SSM Parameter Store, `/trainee-30256/citycare/` | names: `infra/scripts/prod-secrets.sh --list` |
| Backups | `s3://trainee-30256-citycare-s3-backup1/db/` | `k3s/prod/restore.sh --list` |
| Daily report | Databricks job `citycare-daily-report` | the Databricks workspace |

**PROD times (Asia/Dhaka, Monday to Friday):**

| 09:00 | 09:30 | 18:30 | 19:00 |
|---|---|---|---|
| server starts | data extract and daily report | database backup | server stops |

PROD is off at night, on weekends and on the dates in `holiday_dates` (`infra/terraform/prod/variables.tf`). The **public IP changes at every start**.

## 2. Before you start

**Tools:** AWS CLI v2 with the Session Manager plugin, `kubectl`, `terraform` (≥ 1.10), `git`, `curl`, `jq`. On Windows, use WSL. For DEV and Jenkins: Vagrant and VirtualBox.

**Access:** an AWS login for the account, the Git repository, the Jenkins login, and `vagrant/.env` filled in from `vagrant/.env.example`.

Run every command from the repository root. In each new terminal:

```bash
export AWS_REGION=us-east-1
aws sts get-caller-identity        # must print your user

# the PROD server: ID, state and today's IP
aws ec2 describe-instances --filters Name=tag:Name,Values=trainee-30256-citycare-ec2-app-01 \
  Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[].Instances[].[InstanceId,State.Name,PublicIpAddress]' --output text
```

### Connect kubectl to PROD

There is no SSH, and the Kubernetes API is not public. The connection goes through AWS Session Manager.

```bash
# terminal 1: keep it open
aws ssm start-session --target <instance ID> --document-name AWS-StartPortForwardingSession \
  --parameters portNumber=6443,localPortNumber=16443

# terminal 2
aws s3 cp s3://trainee-30256-citycare-s3-backup1/k3s/kubeconfig.yaml ~/.kube/citycare-prod.yaml
chmod 600 ~/.kube/citycare-prod.yaml
sed -i 's#127.0.0.1:6443#127.0.0.1:16443#' ~/.kube/citycare-prod.yaml
export KUBECONFIG=~/.kube/citycare-prod.yaml
kubectl -n citycare-prod get pods
```

Download the file again after a rebuild. The scripts in `k3s/prod/` do all of this by themselves. The file gives full control of PROD: do not share it.

A shell on the server itself: `aws ssm start-session --target <instance ID>`.

## 3. Daily routine

**Morning, after 09:05** (services were ready 109 s after the start on 24 Dec):

```bash
curl -s http://<public IP>/api/health                  # every service "up"
kubectl -n citycare-prod get pods                      # all Running, READY 1/1
kubectl top node                                       # memory: normally about 70 %
```

**After 10:00:** `kubectl -n citycare-prod get cronjob` shows a new LAST SUCCESSFUL time for `data-extract`. Open the report dashboard in Databricks.

**Before a weekend or holiday:** after 19:00, check that the server's state is `stopped`. After 18:35, `k3s/prod/restore.sh --list` shows today's backup last.

**Twice a week:** check the cost ([Cost Report](cost-report.md), §7).

### Look at Grafana

```bash
kubectl -n monitoring port-forward svc/grafana 3000:3000       # http://localhost:3000, user admin
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.GF_SECURITY_ADMIN_PASSWORD}' | base64 -d; echo
```

Start with the dashboard **CityCare · Overview**. For logs: *Explore* → Loki → `{namespace="citycare-prod", level="error"}`.

## 4. Release a change

1. Merge a pull request to `main`. Jenkins starts within about 2 minutes.
2. Jenkins tests and scans the changed services, deploys them to DEV and tests DEV.
3. Check the change in DEV.
4. On the Jenkins build page, click **Release to PROD**. Click **Abort** to keep PROD as it is. It waits up to 8 hours.
5. Jenkins deploys the same image to PROD, tests it, and puts the old image back if anything fails. The result is posted to the Redmine release log.

PROD must be running (09:00–19:00).

| What changed | What happens |
|---|---|
| `services/<name>/` or `frontend/` | only that service is built and released |
| `k3s/monitoring/` | monitoring is deployed, after the same approval |
| `k3s/prod/`, `infra/`, `ci/`, documents only | **nothing is deployed.** `k3s/prod/` goes live with the next service release, or by hand with `k3s/prod/deploy.sh`; `infra/` with `terraform apply` |
| `k3s/dev/` | DEV is deleted and created again, **including its data**, and all 7 services are released |

Details of each stage: [`ci/README.md`](../ci/README.md).

## 5. Roll back

**A failed release is rolled back by Jenkins.** Use this when a release passed the tests but is bad.

```bash
# what runs now
kubectl -n citycare-prod get deploy -o custom-columns=APP:.metadata.name,IMAGE:.spec.template.spec.containers[0].image

# fastest: back to the previous version of one service
kubectl -n citycare-prod rollout undo deployment/<service>
kubectl -n citycare-prod rollout status deployment/<service>

# or a chosen version; the commit must still be in ECR (the last 10 images are kept)
k3s/prod/deploy.sh --tag <commit> --only <service>
```

Then:
1. Check `/api/health` and the feature that was broken.
2. After `rollout undo`, run `k3s/prod/deploy.sh` without options. It keeps the running images and saves the list that a rebuild uses.
3. **Revert the bad commit in `main`.** Otherwise the next release of that service brings the fault back.

Users see no interruption: the old pod serves until the new one is ready. A rollback does not change data in the databases.

## 6. Start, stop and rebuild

| Task | Command |
|---|---|
| Start PROD by hand | `aws ec2 start-instances --instance-ids <instance ID>`, then wait about 2 minutes |
| Stop PROD by hand | `aws ec2 stop-instances --instance-ids <instance ID>` |
| Add a holiday | add the date to `holiday_dates` in `infra/terraform/prod/variables.tf`, then `terraform -chdir=infra/terraform/prod apply` |
| Allow another office address | `allowed_ingress_cidrs` in `infra/terraform/prod/terraform.tfvars`, then the same `apply` |
| Check whether a rebuild would work | `infra/scripts/prod-up.sh --check` (changes nothing) |
| Server is gone: bring PROD back | `make up-prod` |
| Replace the server and prove it | `make rebuild-prod`: PROD is down for about 20 minutes |
| Start DEV and Jenkins | `vagrant up` |

- **A server started by hand in the evening or at a weekend keeps running and costing** until the next weekday 19:00. Stop it yourself.
- **A stop before 18:30 means no backup that day.** Run one first ([§9](#9-backup-and-restore)).
- **Read the Terraform plan before typing `yes`.** Never run `terraform destroy` in `infra/terraform/persistent`: it holds the databases' disk, the backups and the images.
- A rebuild keeps the data and the images. It loses the monitoring history. Jenkins needs no change afterwards.

## 7. Alerts: what to do

Alerts arrive by email from the SNS topic. A `RESOLVED` or `RECOVERED` email follows when it is over.

**First, for every alert:**
```bash
kubectl -n citycare-prod get pods
kubectl -n citycare-prod describe pod <pod>                # the events are at the end
kubectl -n citycare-prod logs <pod> --previous --tail=50   # why it stopped; without --previous: the running one
```
If it started right after a release, [roll back](#5-roll-back) first and look for the cause afterwards.

### From AWS and Databricks

| Email | Meaning | Do this |
|---|---|---|
| EC2 status check alarm | the server or its hardware has a problem | Stop and start the instance (not reboot: a stop moves it to other hardware). Still failing: `make rebuild-prod`, or `make up-prod` if it is gone |
| Health alert: app down | `/api/health` failed twice through the front door | See which service is not `up` in `/api/health`, then `ServiceDown` below |
| Databricks job failed | the report or a data check failed | [Data pipeline runbook](data-pipeline.md#5-runbook). The old report stays as it was |

### Critical: act now

| Alert | Do this |
|---|---|
| `ServiceDown` | Read the pod's events and logs. Scaled to 0: `kubectl -n citycare-prod scale deploy/<service> --replicas=1`. Image error or crash: see §8 |
| `ServiceTargetDown` | The pod runs but does not answer. Read its log, then `kubectl -n citycare-prod rollout restart deployment/<service>` |
| `PodCrashLooping` | Read `logs --previous`. Usual causes: a bad release, a wrong password, or a database that is down |
| `MySQLDown`, `MongoDBDown`, `RabbitMQDown` | Logs of `mysql-0`, `mongo-0` or `rabbitmq-0`, then disk space. Restart: `kubectl -n citycare-prod delete pod <pod>`; the data is kept. Damaged data: [restore](#9-backup-and-restore) |
| `NodeDiskAlmostFull` | On the server: `df -h`. For `/`: `sudo k3s crictl rmi --prune` |
| `APIErrorBudgetBurnFast`, `APILatencyBudgetBurnFast` | Many requests fail or are slow. In Grafana Overview, find the service, then act as for `HighErrorRate` or `HighLatency` |

### Warning: act today

| Alert | Do this |
|---|---|
| `DeploymentReplicasMissing` | `describe` the pod: an image that cannot be pulled, or no free memory |
| `HPAMaxedOut` | Look at the load on the Service dashboard. Raise `maxReplicas` only if the node has free memory |
| `PodRestarting` | Same as `PodCrashLooping` |
| `ContainerOOMKilled` | Compare memory with the limit on the Service dashboard. Raise the limit if the node has room, or find the leak |
| `DBExporterDown` | Run `k3s/prod/deploy.sh`: it sets the exporter users again |
| `HighErrorRate` | Loki: `{app="<service>", level="error"}`, then follow one `request_id` |
| `HighLatency` | Service dashboard: slow route, CPU throttling, database |
| `APIErrorBudgetBurnSlow`, `APILatencyBudgetBurnSlow` | Same as the two rows above, less urgent |
| `BackupFailed` | Read the job's log, then **run a backup by hand before 19:00** ([§9](#9-backup-and-restore)) |
| `DataExtractFailed` | The log names the day and the reason: [Data pipeline runbook](data-pipeline.md#5-runbook) |
| `RabbitMQBacklog`, `RabbitMQNoConsumers` | Are the services running? Read their logs, then restart the consumer |
| `EventsDropped` | Loki: `{app="<service>"} \|= "dropped"`. The event is not sent again: check by hand whether an invoice or profile is missing |
| `NodeDiskFilling` | `df -h` on the server; prune images as above |
| `NodeMemoryLow` | `kubectl top pods -A --sort-by=memory`. How to use less: [`k3s/monitoring/README.md`](../k3s/monitoring/README.md#resources) |
| `NodeCPUHigh` | `kubectl top pods -A --sort-by=cpu`. CPU above the baseline costs extra |
| `MonitoringTargetDown`, `PrometheusRuleFailures` | `kubectl -n monitoring get pods`; run `k3s/monitoring/deploy.sh prod` |
| `AlertmanagerNotificationsFailing` | **Alert emails may not arrive.** `kubectl -n monitoring logs deploy/alertmanager`; check that the SNS subscription is confirmed |

The exact limits, and how to silence an alert during planned work: [`k3s/monitoring/README.md`](../k3s/monitoring/README.md#alert-reference).

**Not covered by an alert:** Kubernetes itself stopped on a healthy server, because all in-cluster checks stop with it. If the site is down and no email came: open a shell on the server and run `sudo systemctl status k3s`, then `sudo systemctl restart k3s`.

## 8. Common problems

| Problem | Cause and fix |
|---|---|
| The site does not open | Is the server running (09:00–19:00)? Did you use **today's** IP? Is your address in `allowed_ingress_cidrs`? |
| `the PROD instance … is 'stopped'` in Jenkins | PROD is off. Start it, then run the build again |
| The SSM tunnel does not open | Wait 2 minutes after a start. Check that the Session Manager plugin is installed |
| `kubectl` cannot reach PROD after a rebuild | Wait 3 minutes and download the kubeconfig again |
| `ImagePullBackOff` | The image is not in ECR, or the server cannot log in: `sudo k3s crictl pull <image>` on the server shows the reason |
| Service log: `authentication failed` | The password in SSM and in the database differ ([§10](#10-change-a-password-or-key)). Do not create new passwords |
| A database pod is `Pending` | Run `k3s/prod/deploy.sh`. If it stays: `lsblk` on the server; the data disk must be mounted at `/var/lib/citycare-data` |
| No emails from the application | PROD sends them to MailHog inside the cluster: `kubectl -n citycare-prod port-forward svc/mailhog 8025:8025` |
| A Jenkins credential disappeared | Credentials added in the UI are lost at each start. Put them in `vagrant/.env`, then `vagrant provision --provision-with jenkins` |

## 9. Backup and restore

```bash
# back up now
JOB=db-backup-manual-$(date +%s)
kubectl -n citycare-prod create job --from=cronjob/db-backup $JOB
kubectl -n citycare-prod wait --for=condition=complete job/$JOB --timeout=300s

k3s/prod/restore.sh --list                                          # the backups, newest last
k3s/prod/restore.sh --backup <YYYY-MM-DD/HHMMSS> --db hcm_billing   # restore one database
k3s/prod/restore.sh                                                 # restore all five from the newest
```

**A restore replaces the whole database.** Everything written after that backup is lost. If the database still opens, make a backup first. Choose the case in the [Recovery Plan](recovery.md#3-recovery-plan).

## 10. Change a password or key

**Never change a database password only in SSM:** the database keeps the old one and the service cannot log in.

> **Not rehearsed.** No PROD password has been changed yet. The commands use the same calls as `deploy.sh`. Do it when a short interruption is acceptable, and make a backup first.

Set up the terminal (kubectl connected to PROD). The value never appears on a command line:

```bash
NS=citycare-prod
NEW=$(openssl rand -hex 24)
put() {   # put <parameter name>: stores $NEW in SSM
  local f; f=$(umask 077; mktemp /dev/shm/citycare.XXXXXX)
  printf '{"Name":"/trainee-30256/citycare/%s","Value":"%s","Type":"SecureString","Overwrite":true}' "$1" "$NEW" > "$f"
  aws ssm put-parameter --cli-input-json "file://$f"; rm -f "$f"
}
```

| What | Steps |
|---|---|
| `backup-db-password`, `extract-db-password` | `put <name>`, then `k3s/prod/deploy.sh` |
| `mysql-exporter-password`, `mongo-exporter-password` | the same, then `kubectl -n $NS rollout restart deploy/mysqld-exporter deploy/mongodb-exporter` |
| `rabbitmq-<service>-password` | `put <name>`, then `k3s/prod/deploy.sh`. It changes the user and restarts the service |
| `rabbitmq-password` (administrator `hcm`, not used by any service) | `printf '%s\n' "$NEW" \| kubectl -n $NS exec -i rabbitmq-0 -c rabbitmq -- rabbitmqctl change_password hcm`, `put rabbitmq-password`, then `k3s/prod/deploy.sh` |
| `jwt-secret`, `internal-api-key` | `put <name>`, `k3s/prod/deploy.sh`, then `kubectl -n $NS rollout restart deployment`. **Everyone is logged out** |
| `appointment-db-password`, `billing-db-password` (MySQL) | the MySQL command below, `put <name>`, `k3s/prod/deploy.sh` |
| `auth-db-password`, `patient-db-password`, `notification-db-password` (MongoDB) | the MongoDB command below, `put <name>`, `k3s/prod/deploy.sh` |
| `grafana-admin-password` | `put grafana-admin-password`, `k3s/monitoring/deploy.sh prod`, then `kubectl -n monitoring rollout restart deploy/grafana` |
| `databricks-token` | create a new token in Databricks, `read -rs NEW`, paste it, `put databricks-token` |
| Jenkins' AWS key | [`ci/README.md`](../ci/README.md#aws-access-the-ci-role), "Changing the key" |
| GitHub, Redmine and smoke-test logins | `vagrant/.env`, then `vagrant provision --provision-with jenkins` |

MySQL (`appointment_svc` or `billing_svc`):
```bash
printf "ALTER USER 'billing_svc'@'%%' IDENTIFIED BY '%s';\n" "$NEW" \
  | kubectl -n $NS exec -i mysql-0 -c mysql -- sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot -h127.0.0.1 --protocol=TCP'
```

MongoDB (`auth_svc` in `hcm_auth`, `patient_svc` in `hcm_patients`, `notification_svc` in `hcm_notifications`):
```bash
printf '%s\n' "const admin = connect('mongodb://127.0.0.1:27017/admin');" \
  "admin.auth(process.env.MONGO_INITDB_ROOT_USERNAME, process.env.MONGO_INITDB_ROOT_PASSWORD);" \
  "admin.getSiblingDB('hcm_auth').updateUser('auth_svc', { pwd: '$NEW' });" \
  | kubectl -n $NS exec -i mongo-0 -c mongo -- mongosh --quiet --nodb --norc --file /dev/stdin
```

**Afterwards:** check `/api/health` and log in once. Close the terminal, so `$NEW` is gone.
**It went wrong?** SSM keeps the old value: `aws ssm get-parameter-history --with-decryption --name /trainee-30256/citycare/<name>` prints it. Set the database and SSM to the same value and run `deploy.sh`.

**The root passwords** (`mysql-root-password`, `mongo-root-password`) have no written procedure. `deploy.sh` and the restore use them, and the database pods read them only when they start. Prepare and test the change in DEV first.

**A secret leaked?** Change it at once, then tell the engineering lead. Removing it from Git is not enough.

## 11. Remove everything (handover)

**This deletes all data and backups.** Follow the order in [`infra/terraform/README.md`](../infra/terraform/README.md), "Handover": `prod/`, then the secrets, then `persistent/`, then `bootstrap/`. Afterwards, check Cost Explorer and the AWS tag editor for `Owner = trainee-30256`.
