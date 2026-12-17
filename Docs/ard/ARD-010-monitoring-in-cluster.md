# ARD-010 · Monitoring inside each cluster (Prometheus, Alertmanager, Loki, Alloy, Grafana)

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 17 Dec 2026

## 1. Status
**Accepted**, 17 Dec 2026. Redmine #660907, #660908 (and the dashboards, alerts and SLO in #660909–#660911).

It replaces the plan for a separate **monitoring VM** on the engineer's PC (project plan §3.3, technical specification §4.11), which would have received PROD's metrics and logs through an SSM tunnel.

## 2. Context
Must-have 5 (checkpoint 3, 18 Dec): the health of every service is visible, an alert fires when something breaks, and a service level is measured. BR-05.4: "PROD is down" must still be reported while the engineer's PC is off.

Constraints:
- **PROD is one `t3a.medium`** (4 GB, burstable CPU). `free -h` on 17 Dec: 1.7 GiB available with the whole app running.
- **Nothing in PROD is public** except ports 80/443. The k3s API is reached only through an SSM port-forward, opened from the PC.
- **No Helm, no operators** (project decision, 3 Dec): plain manifests only.
- **DEV is rebuilt often.** A full DEV deploy deletes the `citycare-dev` namespace.
- Promtail, the log shipper named in the plan, reached end of life in 2026; Grafana Alloy replaces it.

Building it showed why the monitoring-VM design does not work:
1. **An SSM port-forward only carries traffic from the PC into the instance.** The VM could pull from PROD, but PROD could not push to the VM. A Prometheus agent in PROD could not `remote_write` to it.
2. **A Prometheus agent cannot be queried and evaluates no rules.** PROD would still need a full Prometheus to alert, and a Loki or a buffer for logs.
3. **The VM is off when the PC is off**, so PROD alerts would stop every evening. The SNS backstop would be the only alerting.

## 3. Decision
**One monitoring stack in each cluster**, namespace `monitoring`, from `k3s/monitoring/` (plain manifests and one `deploy.sh dev|prod`):

| Component | Version | Role |
|---|---|---|
| Prometheus | v3.17 | scrapes every 30 s; 8 days or 1 GB of history; evaluates the alert and SLO rules |
| Alertmanager | v0.35 | DEV: email to MailHog. PROD: the **existing SNS alert topic**, signed with **role-alert** through the node role (IMDSv2), like the health-alert CronJob. No AWS key in the cluster |
| Loki | 3.7 | single binary, 7 days of logs on a local volume |
| Grafana Alloy | v1.23 | reads pod logs through the API (`pods/log`): no hostPath, runs as non-root |
| kube-state-metrics | v2.21 | replicas, restarts, OOM kills, CronJob runs |
| node-exporter | v1.13 | node CPU, memory and disks, including the data volume |
| Grafana | **11.6** | dashboards from Git; datasources provisioned; port-forward only |
| mysqld-exporter, mongodb-exporter | v0.21, 0.56 | in the app namespace, with **their own read-only database users** |

The application side (#660907): every service serves `/metrics` (prom-client, prometheus-client) with the same metric names and labels, and writes JSON log lines carrying a **request id**. nginx creates the id, and it travels through the gateway, the services' calls to each other, and the RabbitMQ message headers.

**Deployed by Jenkins:** stage *Monitoring DEV* runs when `k3s/monitoring` changes or the namespace is missing in DEV. Stage *Monitoring PROD* runs after the same approval step as app releases.

## 4. Options considered
| Option | Why not |
|---|---|
| **Monitoring VM on the PC, pulling through the SSM tunnel** (the plan) | Needs a tunnel that is always up and an IAM session that never expires. Alerting stops when the PC is off. A pull across the tunnel also needs the PROD Prometheus to be reachable, so PROD runs a Prometheus anyway. |
| **Prometheus agent in PROD, `remote_write` to the VM** | The tunnel direction makes it impossible (point 1 above). |
| **kube-prometheus-stack / Prometheus Operator** | Helm, or the operator plus about 30 CRDs. The default bundle runs 2 Prometheus and 3 Alertmanager replicas, which does not fit 4 GB. |
| **Amazon Managed Prometheus / Grafana, CloudWatch Logs** | Costs money per sample and per user, needs more IAM, and the trainee guardrails limit the services. The handbook also expects the open-source stack. |
| **Promtail** | End of life. Alloy is its supported successor and reads the same LogQL labels. |
| **Grafana 12.4 or 13.3** (the newest lines) | Measured with 0.5 CPU: 13.3 needed 253 MiB and 90 s to become ready; 12.4 needed 233 MiB. 11.6, the previous line, still patched, needs 74 MiB and 35 s. Every dashboard feature used here exists in 11.6. |
| **Alloy as a DaemonSet with hostPath `/var/log/pods`** | The usual setup, but it runs as root with a host mount. On one node the API stream does the same work without either. |
| **Exporter users created by the database init scripts** | Those run only on an empty volume. The PROD data volume already exists, so `deploy.sh` creates or updates the users on every run, with the password on stdin. |

## 5. Why this choice
- **Alerts don't depend on the PC.** PROD's Alertmanager sends to SNS from inside AWS, 24 hours a day, while PROD runs. The EC2 alarm and the health-alert CronJob stay as a backstop for when k3s itself is down.
- **The same stack in DEV and PROD.** A rule or dashboard is tested in DEV first and reaches PROD through the pipeline, like the app.
- **It fits.** About 550 MiB measured, 624 MiB requested, out of 1.7 GiB available on PROD.
- **Least privilege:** read-only RBAC (no Secrets, no `nodes/proxy`), Pod Security `baseline` enforced on `monitoring` (every pod meets `restricted`). Only node-exporter is privileged, alone in `monitoring-host`. Default-deny network policies, no ingress, exporters with their own read-only DB users. Kubelet TLS is verified against the cluster CA.

## 6. Consequences
**Positive**
- Metrics and logs survive the full DEV deploy (separate namespace).
- One request id finds a request in the logs of every service it touched.
- The DEV alert path can be tested freely (MailHog). In PROD the same rules send real email.

**Negative, and how it's handled**
- **History lives on the node's root disk** (`local-path`). It survives restarts and the nightly stop, not a rebuild of the node. The SLO window is 7 days, so a rebuild resets the SLO numbers. That is accepted for a 2-week project and written in the release declaration.
- **PROD memory is tighter.** The budget is written into requests and limits, and `free -h` is checked after each monitoring deploy. Ways to cut it are in `k3s/monitoring/README.md` ("Resources").
- **Grafana is one major version behind.** It is pinned to the patched 11.6 line; move up when a release fits in the memory budget.
- **No access from outside** to Grafana, Prometheus or Alertmanager. People use `kubectl port-forward` (PROD: through the SSM tunnel). This is deliberate: nothing new is exposed.
- **Two more SSM parameters for the app deploy** (`mysql-exporter-password`, `mongo-exporter-password`) and one for Grafana (`grafana-admin-password`). `infra/scripts/prod-secrets.sh` creates them; a PROD deploy stops until they exist.

## 7. Links
- `k3s/monitoring/` (manifests, `deploy.sh`, `README.md`), `k3s/{dev,prod}/14-db-exporters.yaml`
- `services/*/src/lib/logger.js`, `metrics.js`; `services/notification-service/app/logger.py`, `metrics.py`; `frontend/nginx.conf`
- `ci/Jenkinsfile` (stages *Monitoring DEV* and *Monitoring PROD*), `ci/scripts/changed-services.sh`
- BRD BR-05.1–05.4 · must-have 5 (handbook §4) · replaces project plan §3.3
