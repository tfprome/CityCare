# CityCare PROD infrastructure (Terraform)

Everything on AWS is built from this folder (AWS guideline rule 5). It follows `req/03_AWS_Guideline.md` and `Docs/project-plan.md` §3.2–3.3:
- one region (`us-east-1`);
- the five tags through `default_tags`;
- names `trainee-30256-citycare-<type>-<role>`;
- one `t3a.medium` with ≤ 30 GB of gp3;
- no NAT, Elastic IP or load balancer;
- the trainee permissions boundary on every role;
- SSM instead of SSH.

## Three stacks: what survives a PROD rebuild

| Stack | State | Holds | Destroyed |
|---|---|---|---|
| `bootstrap/` | local (gitignored) | S3 `…-s3-iac-state`: the state of the two stacks below | last, at handover |
| `persistent/` | S3 `persistent/terraform.tfstate` | raw data bucket, backup bucket, 7 ECR repos (immutable tags), **EBS data volume** (MongoDB, MySQL, RabbitMQ), SNS alert topic + email | at handover |
| `prod/` | S3 `prod/terraform.tfstate` | VPC, subnet, IGW, S3 gateway endpoint, security group (80/443 from `allowed_ingress_cidrs` only), 5 IAM roles, the EC2 instance, data-volume attachment, stop/start schedules, status-check alarm | freely: the rebuild drill (BR-02.3) |
| *(script)* `infra/scripts/prod-secrets.sh` | none | SSM SecureStrings `/trainee-30256/citycare/*` | at handover, with `--delete` |

The secrets are **not** Terraform resources. Terraform would copy their values into the state file. A `prod` destroy would also delete them, while the databases on the kept data volume still need them. The script creates a parameter only if it is missing, so a rebuild finds the same passwords.

`prod/` reads the persistent outputs (AZ, data volume ID, bucket and repo ARNs, SNS topic) through `terraform_remote_state`.

## PROD data flow

```
 Engineer PC                                AWS us-east-1   (tags: Owner=trainee-30256, Project=citycare, Environment=prod)
 ───────────                                ────────────────────────────────────────────────────────────────────────────
 Jenkins (DEV VM) ── docker push, after approval ──▶ ECR ×7  (immutable tags, scan on push)            [persistent]
      │                                                 │ kubelet pulls by digest (node role + ecr-credential-provider)
      │ kubectl over SSM port-forward                   ▼
      │                         ┌─ VPC 10.30.0.0/16 ─ public subnet us-east-1a ─────────────────────────┐  [prod]
 Monitoring VM ─ SSM tunnel ────┤  EC2 t3a.medium  ec2-app-01   SG: 80/443 from allowed_ingress_cidrs   │
      │                         │   k3s ─ Traefik ─▶ frontend ─▶ api-gateway ─▶ auth / patient /         │
 Office ── http://<ip>.sslip.io ┤                                   appointment / billing / notification │
                                │                  MongoDB · MySQL · RabbitMQ  (static PVs)              │
                                │                         │ /var/lib/citycare-data                       │
                                │   root gp3 20 GB  (OS, k3s, images — deleted with the instance)        │
                                │   data gp3 10 GB  ebs-data-01  (attached; survives rebuilds)  ─────────┼─ [persistent]
                                │   CronJobs: backup (role-backup)   export (role-export)                │
                                │             health-alert (role-alert) ─ Traefik /api/health ─ fail ──┼─▶ SNS
                                └──────────────────── S3 gateway endpoint ──────────────────────────────┘
                                                │                                   │
                                                ▼                                   ▼
                                  s3-backup  (14-day expiry)          s3-data-raw  (write-once)     [persistent]
                                                                                    │ Databricks Files API push
                                                                                    ▼
                                                                    Databricks Volume → bronze → silver → gold → dashboard

 SSM Parameter Store /trainee-30256/citycare/*   created by prod-secrets.sh · read by deploy.sh (node role)
                                                 and the export job (databricks-token) · kept across rebuilds
 EventBridge Scheduler ── 09:00 start / 19:00 stop (Asia/Dhaka, Mon–Fri) ──▶ EC2
 CloudWatch alarm  StatusCheckFailed ───────────────────────────────────────────────────────────────────▶ SNS ─▶ email   [persistent]
```

**What moves where**

| Flow | Path | Identity |
|---|---|---|
| Release | Jenkins → ECR → kubelet on EC2 | Jenkins AWS credentials (push); node role (pull) |
| Admin / deploy | `kubectl` → SSM port-forward → k3s API on `127.0.0.1:6443` | your IAM user; no open port |
| User traffic | `allowed_ingress_cidrs` (office IP while building) → SG 80/443 → Traefik → services | — |
| App data | services → MongoDB / MySQL / RabbitMQ → EBS data volume | per-service DB users from SSM |
| Backups | backup CronJob → S3 gateway endpoint → `s3-backup` | `role-backup`, assumed from the node role |
| Business data | export CronJob → `s3-data-raw` → Databricks Volume | `role-export` (PutObject only + token) |
| Alerts | status-check alarm → SNS (server dead); health-alert CronJob → Traefik `/api/health` → SNS (app dead); monitoring VM for everything else | CloudWatch; `role-alert`, assumed from the node role |
| Cost | Scheduler stops the server at night | `role-scheduler` |

## Order

**First build**
```bash
# 0. fill in terraform.tfvars in each stack (copy terraform.tfvars.example); persistent also needs alert_email
cd infra/terraform/bootstrap  && terraform init && terraform apply
cd ../persistent              && terraform init -migrate-state && terraform apply   # moves the local state into S3
#                                confirm the SNS subscription email AWS sends you
cd ../../..                   && infra/scripts/prod-secrets.sh
cd infra/terraform/prod       && terraform init && terraform apply
# then: k3s/prod/deploy.sh over the SSM tunnel (output kubectl_tunnel)
```

**Rebuild drill (BR-02.3):** `terraform destroy` then `terraform apply` in `prod/` only (`make destroy-prod`, `make up-prod`). Data volume, images, buckets, alerts and secrets stay. `user_data` sees the volume already has a filesystem and does not format it. On every boot the node uploads its k3s kubeconfig to `s3://<backup bucket>/k3s/kubeconfig.yaml` (node role: `s3:PutObject` on that one key). That is how `k3s/prod/deploy.sh` and Jenkins reach the cluster without SSM Run Command, which trainees may not use.

**Handover (destroy everything):**
1. `terraform destroy` in `prod/`.
2. `infra/scripts/prod-secrets.sh --delete`.
3. `terraform destroy` in `persistent/`.
4. `terraform destroy` in `bootstrap/`.
5. Check Cost Explorer and the tag editor (`Owner = trainee-30256`) for anything left.

## Checks after `prod` apply
- `aws ssm start-session --target <instance_id>`, then:
  - `lsblk`: the data disk is mounted at `/var/lib/citycare-data`;
  - `sudo k3s kubectl get nodes`: Ready;
  - `/var/log/citycare-user-data.log`: no errors.
- **Node or k3s missing?** Read the first-boot log without logging in: `aws ec2 get-console-output --instance-id <id> --latest`. After fixing the cause, either re-run it on the node with `sudo bash /var/lib/cloud/instance/scripts/part-001` (every step is guarded), or change the code and `terraform apply` (a `user_data` change replaces the instance).
- Stop and start the instance: the mount comes back and k3s starts after it.
- Pull an ECR image on the node (`sudo k3s crictl pull <repo>:<tag>`) to prove the credential provider works.
- Rebuild drill: after `prod` destroy and apply, `terraform -chdir=persistent output data_volume_id` is the volume attached to the new instance, and the row counts are unchanged. The drill below checks all of this and records it.

## Rebuild drill, timed (BR-02.3)

It proves 3 things: the server is replaced from code, the app comes back with the **same images**, and the **data survives**. `infra/scripts/prod-rebuild-drill.sh` records the evidence in `reports/rebuild-drill/<run id>/`. Run it on a weekday before 19:00 Asia/Dhaka (the schedule stops the server then), and when `main` is at the commit PROD runs (`before` checks this).

1. In the PROD UI, log in as a patient and **book a test appointment**.
2. `make drill-before`: records the instance, data volume, the ECR digest of each service and the test appointment (IDs, date, time and status only). It asks you to confirm the appointment.
3. `make drill-rebuild`: writes **START**, runs `terraform destroy` and `terraform apply` in `prod/` (answer `yes` to each), then waits for the new node (SSM agent online, new kubeconfig in S3, node Ready).
4. Jenkins: job `citycare` → *Build with Parameters* → **`BUILD_ALL=true`** → **Release to PROD**. The SHA is already in ECR, so nothing is pushed again and PROD gets the same digests. DEV gets them too, because `build.sh` pulls a SHA that is already in ECR instead of building it again.
5. `make drill-after`: waits until all 7 services and 3 data stores are Ready, writes **END**, compares with step 2 and writes `summary.md`: PASS/FAIL per claim, the timestamps and the rebuild time. Paste it into Redmine.

## Notes
- Ingress is limited to `allowed_ingress_cidrs` in `prod/terraform.tfvars` (the office IP while building). Set `["0.0.0.0/0"]` and apply before the checkpoint and the final demo. There is no public health probe (Lambda) for this reason. The in-cluster `health-alert` CronJob checks the app from inside. Known gap: k3s itself down on a healthy server isn't reported while the PC is off.
- Holidays: `holiday_dates` in `prod/variables.tf` (now 16 and 25 Dec 2026). The weekday start is split into date windows around them, so the server is not started on a holiday: it stops at 19:00 the evening before, as usual, and starts again at 09:00 on the next working day (17 Dec and 28 Dec). A window is removed once its last 09:00 start has passed (AWS refuses a schedule that can never fire), so after 09:00 on 15 Dec only `start-after-20261216`, `start-after-20261225` and `stop` remain. Past dates are ignored.
- Schedules can't be tagged and sit in the `default` group: a custom schedule group can't be deleted under the trainee policy. Their names carry the `trainee-30256-` prefix. (An empty `trainee-30256-citycare-schedules` group from an earlier run is left over: the trainer has to delete it.)
- `ignore_changes = [ami]`: a new Ubuntu AMI does not replace the server on a routine apply. A rebuild picks it up.
- Root (20 GB) + data (10 GB) = 30 GB. A precondition in `prod/ec2.tf` refuses anything bigger.
- If AWS refuses a create, check the tag, the name prefix, the instance type and storage, and the boundary. Then send the exact error to the trainer (guideline §2).
