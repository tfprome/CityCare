# CityCare monitoring: Prometheus, Alertmanager, Loki, Alloy, Grafana

Metrics, logs and alerts for CityCare, one stack inside each cluster (DEV and PROD), in the namespace `monitoring`. Plain manifests, no Helm, no operator. Why it runs in the cluster and not on a separate VM: [ARD-010](../../Docs/ard/ARD-010-monitoring-in-cluster.md).

```text
 citycare-<env>                         monitoring                                    out
 ─────────────                          ──────────                                    ───
 6 services  /metrics ──┐
 rabbitmq    :15692   ──┤  scrape 30 s
 mysqld-exporter :9104──┼──────────────▶ Prometheus ──rules──▶ Alertmanager ──▶ DEV:  MailHog (email)
 mongodb-exporter:9216──┤                (8 days)                           └─▶ PROD: SNS topic (email)
 kubelet/cAdvisor     ──┤                    ▲
 kube-state-metrics   ──┤                    │
 node-exporter (monitoring-host) ───────────┘│
                                              │
 pod logs ── API (pods/log) ──▶ Alloy ──▶ Loki (7 days)
                                              │
                                   Grafana ◀──┴── kubectl port-forward (no ingress)
```

## Deploy

**Jenkins deploys it.** Stage *Monitoring DEV* runs `deploy.sh dev` when a file here changes (README edits excepted), on the first build, or when the `monitoring` namespace is missing in DEV. Stage *Monitoring PROD* runs `deploy.sh prod` after the PROD approval. See `ci/README.md`.

By hand (same script, safe to run again):

```bash
./k3s/monitoring/deploy.sh dev     # the cluster of the current kubectl context
./k3s/monitoring/deploy.sh prod    # through SSM, like k3s/prod/deploy.sh (needs aws, session-manager-plugin)
```

Before the first PROD deploy, the SSM parameter `grafana-admin-password` must exist: run `infra/scripts/prod-secrets.sh`, which creates only the missing ones. The same run adds `mysql-exporter-password` and `mongo-exporter-password`, which `k3s/prod/deploy.sh` now needs.

A component restarts only when its own configuration changed. `deploy.sh` hashes each configuration into the pod annotation `citycare/config-hash`.

## Open the UIs

Nothing here has an ingress. Use port-forward. In PROD, keep the SSM tunnel to the k3s API open first (`k3s/prod/README.md`, "Reaching the cluster") and set `KUBECONFIG=~/.kube/citycare-prod.yaml`.

```bash
kubectl -n monitoring port-forward svc/grafana 3000:3000         # http://localhost:3000, user admin
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.GF_SECURITY_ADMIN_PASSWORD}' | base64 -d; echo
kubectl -n monitoring port-forward svc/prometheus 9090:9090      # http://localhost:9090/targets
kubectl -n monitoring port-forward svc/alertmanager 9093:9093    # http://localhost:9093 (silences)
kubectl -n citycare-dev port-forward svc/mailhog 8025:8025       # DEV alert emails: http://localhost:8025
```

## Files

| File | Contents |
|---|---|
| `00-namespace-rbac.yaml` | Namespaces `monitoring` (Pod Security `baseline` enforced, `restricted` warned) and `monitoring-host` (privileged, node-exporter only). Read-only ClusterRoles for Prometheus, kube-state-metrics and Alloy. |
| `10-prometheus.yaml` | Prometheus v3, 8 days or 1 GB of history on a 2 Gi `local-path` volume. |
| `11-alertmanager.yaml` | Alertmanager. Config from `alertmanager/<env>.yml`. |
| `12-loki.yaml` | Loki 3, single binary, 7 days of logs on a 2 Gi `local-path` volume. |
| `13-alloy.yaml` | Grafana Alloy: ships pod logs to Loki through the API. Replaces Promtail (end of life). |
| `14-kube-state-metrics.yaml` | Object state: available replicas, restarts, OOM kills, CronJob runs. |
| `15-node-exporter.yaml` | Node CPU, memory, disks (`/` and `/var/lib/citycare-data`), network. |
| `20-grafana.yaml` | Grafana 11.6 with provisioned datasources and dashboards. |
| `50-network-policies.yaml` | Default deny in `monitoring`, then one rule per path (scrape, Grafana → Prometheus/Loki/Alertmanager, Alloy → Loki). |
| `config/prometheus.yml` | Scrape jobs. `APP_NS` and `ENV` are filled in by `deploy.sh`. |
| `config/loki.yaml`, `config/alloy.alloy` | Log storage and shipping. |
| `config/grafana-*.yaml` | Datasources (uids `prometheus`, `loki`, `alertmanager`) and the dashboard folder. |
| `alertmanager/dev.yml`, `prod.yml`, `citycare.tmpl` | Routing (same tree in both), receivers, and the plain-text message. |
| `rules/alerts.yaml` | Alert rules (#660910): services, pods, databases, queue, node, the monitoring stack. |
| `rules/slo.yaml` | The SLO (#660911): recorded SLIs, the 7-day window and error budgets, burn-rate alerts. |
| `rules/tests/*.yaml` | promtool unit tests of the rules. Not deployed; `ci/scripts/check-monitoring.sh` runs them (Jenkins: *Monitoring DEV*). |
| `dashboards/*.json` | Grafana dashboards (#660909). |

The database exporters are **not** here. They run next to the databases in the app namespace (`k3s/<env>/14-db-exporters.yaml`) and are deployed by `k3s/<env>/deploy.sh`, which also creates their read-only database users.

## What is scraped

| Job | Targets | How |
|---|---|---|
| `pods` | every pod with `prometheus.io/scrape: "true"` in the app namespace, `monitoring`, `monitoring-host` and `kube-system` | annotations `prometheus.io/port` and `/path`. The `job` label is the app name (`app.kubernetes.io/name`), so `up{job="billing-service"}` |
| `kube-state-metrics` | kube-state-metrics | its own job: `honor_labels` keeps the namespace and pod of the object it describes |
| `kubelet-cadvisor` | each node's kubelet, `:10250/metrics/cadvisor` | ServiceAccount token, TLS verified with the cluster CA. Only container CPU, memory and network are kept |
| `prometheus` | itself | |

What the app namespace exposes:

| Target | Port | Metrics |
|---|---|---|
| auth, patient, appointment, billing, notification, api-gateway | service port | `http_requests_total{service,method,route,status}`, `http_request_duration_seconds` (bucket at 0.5 s for the SLO), `events_published_total`, `events_consumed_total{result}`, process metrics |
| rabbitmq | 15692 | built-in `rabbitmq_prometheus` plugin: queues, consumers, messages |
| mysqld-exporter | 9104 | `mysql_up`, connections, queries, InnoDB |
| mongodb-exporter | 9216 | `mongodb_up`, connections, operations, sizes. WiredTiger internals are dropped at scrape time (2,600 → 470 series) |

The app's network policy (`allow-metrics-from-prometheus`) lets only the Prometheus pod reach these ports.

## Dashboards

In Grafana, folder **CityCare**. Each dashboard has a *Namespace* picker (`citycare-dev` or `citycare-prod`), so the same JSON works in DEV and PROD.

| Dashboard | Answers | Main panels |
|---|---|---|
| **CityCare · Overview** (`citycare-overview`) | Is everything healthy right now? | Firing alerts; one table row per service (up, replicas, requests/s, 5xx %, p95, restarts in 1 h) with links to the service dashboard; the **service level** (7-day availability and latency, budgets left, burn rate); RabbitMQ, MySQL, MongoDB, node memory and disk |
| **CityCare · Service** (`citycare-service`) | What is wrong with this one service? | Pick the service. Requests by route and status, error ratio, latency p50/p95/p99 and the share under 0.5 s (SLO); replicas and HPA, restarts and the last termination reason (OOMKilled), CPU/memory against limits, throttling; RabbitMQ events published and consumed; event-loop lag; log lines by level and the logs, with a search box |
| **CityCare · Data & platform** (`citycare-platform`) | Are the data stores, the node and the monitoring stack OK? | RabbitMQ queue depth and message rates; MySQL and MongoDB up, connections, queries; StatefulSets; node CPU, memory, disks (`/`, `/var/lib/citycare-data`), network; memory of the monitoring pods against the ARD-010 budget |

The service panels are empty until the services are deployed and serving traffic. RabbitMQ exposes queue depth only as a total over all queues; the per-service view is the services' own `events_published_total` / `events_consumed_total`.

To change a dashboard, edit its JSON in `dashboards/` and run `deploy.sh`; Grafana reloads it within about a minute. To start from the UI: change the panel there, then *Share → Export → Save to file*, and replace the JSON in `dashboards/`, keeping its `uid`.

## Logs

Every service writes one JSON object per line: `{time, level, service, request_id, msg, …}`. Alloy reads the logs of the app namespace and `monitoring`. The Loki labels are kept few, because each label value makes a new stream: `namespace`, `app`, `container`, `level` (plus `cluster`, and `service_name`, which Loki adds). `request_id` and `pod` are stored next to each line as structured metadata, so they can be searched without being labels.

In Grafana, *Explore* → Loki:

```logql
{namespace="citycare-prod", app="api-gateway"}                      # one service
{namespace="citycare-prod", level="error"}                          # every error
{namespace="citycare-prod"} | request_id="3f6c…"                    # one request through every service
{app="billing-service"} | json | route="/invoices/:id" | status>=500
```

The request id comes from nginx (`$request_id`). Every service returns it as `X-Request-ID`, so the id of a failed call can be read in the browser's network tab.

## Alerts

`rules/alerts.yaml` holds the rules; Alertmanager groups them by `alertname` and `job`. `critical` is sent after 10 s and repeated every hour; `warning` after 30 s, repeated every 4 hours. A `critical` alert for a job silences that job's `warning` alerts. Every alert carries `job` (the app's name, also for kube-state-metrics series) and `severity`.

Planned events stay quiet: the down and crash alerts wait **10 minutes after the node boots** (the nightly PROD stop; `node_boot_time_seconds`) and **10 minutes after the app namespace is created** (a full DEV deploy recreates `citycare-dev`). The restart alert waits 20 minutes, because it looks back 15.

- **DEV:** email to `ops@citycare-dev.local` in MailHog.
- **PROD:** the SNS alert topic, the same email list as the EC2 status-check alarm and the health-alert CronJob. The subject starts with `[CityCare PROD][alertmanager]`. Alertmanager signs with role-alert, assumed with the node role through IMDSv2, so there is no AWS key in the cluster.

Send a test alert (DEV), then look in MailHog:

```bash
kubectl -n monitoring port-forward svc/alertmanager 9093:9093 &
curl -XPOST localhost:9093/api/v2/alerts -H 'Content-Type: application/json' \
  -d '[{"labels":{"alertname":"ManualTest","severity":"warning","job":"manual"},"annotations":{"summary":"test"}}]'
```

### Prove that an alert fires (DEV, CP3 "kill a service")

```bash
kubectl -n monitoring port-forward svc/prometheus 9090:9090 &        # http://localhost:9090/alerts
kubectl -n citycare-dev port-forward svc/mailhog 8025:8025 &          # http://localhost:8025
kubectl -n citycare-dev scale deploy/billing-service --replicas=0     # kill the service
```

About 1.5 minutes later `ServiceDown` is *firing* in Prometheus (`/alerts`), and MailHog has
`[CityCare DEV][alertmanager] FIRING (1): ServiceDown - billing-service`. Then:

```bash
kubectl -n citycare-dev scale deploy/billing-service --replicas=1     # RESOLVED email follows within ~5 minutes
```

In PROD the same rule sends the same message through SNS (`[CityCare PROD][alertmanager] ...`).

### Alert reference

| Alert | Severity | Fires when | First thing to check |
|---|---|---|---|
| `ServiceDown` | critical | a service (or the frontend) has 0 available replicas for 1 min: scaled to 0, or no pod is ready | `kubectl -n <ns> get pods -l app.kubernetes.io/name=<job>`, `describe pod`, the Service dashboard |
| `ServiceTargetDown` | critical | pods exist but none answers `/metrics` for 2 min | pod logs; network policy `allow-metrics-from-prometheus` |
| `DeploymentReplicasMissing` | warning | fewer replicas than wanted for 10 min (app or monitoring) | `kubectl describe deploy/<job>`: image pull, scheduling, memory |
| `HPAMaxedOut` | warning | the HPA has wanted its maximum for 15 min | load on the Service dashboard; raise `maxReplicas` only if the node has room |
| `PodCrashLooping` | critical | a container is in CrashLoopBackOff for 5 min | `kubectl logs --previous`, the *Last termination* panel |
| `PodRestarting` | warning | more than 2 restarts in 15 min | same as above |
| `ContainerOOMKilled` | warning | a container restarted after an OOM kill | memory against limit on the Service dashboard; raise the limit or find the leak |
| `MySQLDown`, `MongoDBDown`, `RabbitMQDown` | critical | the exporter says down, or the StatefulSet has no ready pod, for 1 min | `kubectl -n <ns> logs <mysql\|mongo\|rabbitmq>-0`, PVC and disk space |
| `DBExporterDown` | warning | an exporter cannot be scraped for 5 min | `mysql_up`/`Access denied` row in *Troubleshooting* |
| `HighErrorRate` | warning | more than 5 % 5xx for 10 min (services with ≥ 0.05 req/s) | Loki `{app="<job>", level="error"}`, then follow a `request_id` |
| `HighLatency` | warning | p95 above 0.5 s for 10 min (same traffic guard) | *Latency p95 by route*, CPU throttling, database panels |
| `BackupFailed` | warning | PROD: the last scheduled `db-backup` run has not succeeded 25 min after it started (or it never succeeded) | `kubectl -n citycare-prod logs job/<latest db-backup job> --all-containers`; then run one by hand (`k3s/prod/README.md`, "Backups") |
| `DataExtractFailed` | warning | PROD: the last scheduled `data-extract` run (09:30) has not succeeded after 65 min | `kubectl -n citycare-prod logs job/<latest data-extract job> --all-containers` names the day, step and reason; then `Docs/data-pipeline.md`, "Runbook" |
| `RabbitMQBacklog` | warning | more than 100 ready messages for 10 min | *Events consumed* of the consumers, their logs |
| `RabbitMQNoConsumers` | warning | 0 consumers for 5 min | are the consuming services running? their RabbitMQ connection logs |
| `EventsDropped` | warning | a consumer gave up on an event in the last 15 min | Loki `{app="<job>"} \|= "dropped"` |
| `NodeDiskFilling` / `NodeDiskAlmostFull` | warning / critical | under 15 % free for 10 min / under 5 % for 5 min on `/` or `/var/lib/citycare-data` | `df -h`; images (`k3s crictl rmi --prune`), Prometheus/Loki retention |
| `NodeMemoryLow` | warning | under 10 % memory available for 10 min | *Memory per pod*; *Resources* above for what to cut |
| `NodeCPUHigh` | warning | over 90 % CPU for 30 min | which pod (*CPU* panels); burstable credits on PROD |
| `MonitoringTargetDown` | warning | a monitoring component cannot be scraped for 5 min | `kubectl -n monitoring get pods` |
| `AlertmanagerNotificationsFailing` | warning | notifications fail for 10 min (the email about it may not arrive) | PROD email row in *Troubleshooting* |
| `PrometheusRuleFailures` | warning | a rule failed to evaluate | Prometheus *Status → Rule health* |

Known gap: a Deployment that is **deleted** (not scaled to 0) leaves no series, so no rule fires. In PROD the health-alert CronJob still reports `/api/health` failing; in DEV a full deploy deletes the namespace on purpose.

Change a rule: edit `rules/*.yaml` and its test in `rules/tests/`, run `ci/scripts/check-monitoring.sh` (needs Docker), then `deploy.sh` (Prometheus restarts only when the rules changed).

To silence an alert during planned work: Alertmanager UI → *New silence*, or `amtool silence add alertname=ServiceDown job=billing-service --duration=1h --alertmanager.url=http://localhost:9093`. Silences are kept on an emptyDir, so a restart of the Alertmanager pod clears them.

## Service level (SLO)

BR-05.3, measured over a **7-day** window at the **api-gateway** (every `/api` request from nginx passes through it; `GET /api/health`, the health-alert probe, is left out):

| SLI | Objective | Error budget (7 days) | Recorded as |
|---|---|---|---|
| Availability: requests that do not return 5xx | **99.5 %** | 0.5 % of requests | `slo:api_availability:ratio_7d`, `slo:api_error_budget_remaining:ratio_7d` |
| Latency: requests that take under 0.5 s | **95 %** (p95 < 500 ms) | 5 % of requests | `slo:api_latency_good:ratio_7d`, `slo:api_latency_budget_remaining:ratio_7d` |

The short windows are recorded too (`slo:api_error_ratio:rate5m|30m|1h|6h`, `slo:api_slow_ratio:…`, `slo:api_requests:…`). On the **Overview** dashboard, the row *Service level* shows the 7-day numbers, the budget left (100 % untouched, 0 % spent, below 0 missed) and the burn rate.

**Burn-rate alerts** (multiwindow; burn rate 1 = the budget lasts exactly 7 days):

| Alert | Severity | Fires when | Budget gone in |
|---|---|---|---|
| `APIErrorBudgetBurnFast` | critical | error ratio over 7.2 % (14.4 × 0.5 %) in the last hour **and** the last 5 min, for 2 min | ~12 h |
| `APIErrorBudgetBurnSlow` | warning | over 3 % (6 × 0.5 %) in the last 6 h **and** 30 min, for 15 min | ~28 h |
| `APILatencyBudgetBurnFast` | critical | over 72 % of requests slower than 0.5 s, 1 h and 5 min | ~12 h |
| `APILatencyBudgetBurnSlow` | warning | over 30 % slower than 0.5 s, 6 h and 30 min | ~28 h |

They need at least 0.005 requests/s (18 an hour) in the long window, so one failed request in a quiet night does not page. They carry `job="api-gateway"`: a fast burn mutes the slow one. What to do: find the service on the Overview (*5xx % by service*, *p95 latency by service*), then its Service dashboard and logs.

Limits: if the gateway itself is down there is no traffic to measure (`ServiceDown` and the health-alert CronJob report it). The window is history on the node's disk: a node rebuild starts it again (ARD-010).

To see it move in DEV, call a route that fails or is slow in a loop for a few minutes, for example with MySQL stopped (`kubectl -n citycare-dev scale statefulset/mysql --replicas=0`, then `--replicas=1`).

## Resources

Measured on WSL k3s on 17 Dec 2026, idle, before the app services were scraped:

| Pod | Memory | Request / limit |
|---|---|---|
| prometheus | 70 Mi | 200 / 512 Mi |
| loki | 139 Mi | 128 / 384 Mi |
| grafana | 165 Mi | 96 / 256 Mi |
| alloy | 76 Mi | 64 / 192 Mi |
| kube-state-metrics | 39 Mi | 32 / 96 Mi |
| alertmanager | 26 Mi | 32 / 96 Mi |
| node-exporter | 19 Mi | 24 / 64 Mi |
| mysqld-exporter + mongodb-exporter (app namespace) | 16 Mi | 48 / 160 Mi |
| **Total** | **≈ 550 Mi** | **624 Mi requested** |

Prometheus grows with the series it holds (12,000 at idle; the six services add their request histograms). On PROD, check with `free -h` on the node, or `kubectl top pods -A`, after the deploy. If memory gets tight: cut Prometheus retention to 4 days (`--storage.tsdb.retention.time`), then drop the mysqld-exporter's `mysql_global_variables_*` series.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| A target is `down` with `context deadline exceeded` | A network policy blocks it. App namespace: the port must be in `allow-metrics-from-prometheus`. `monitoring`: in `allow-scrape-from-prometheus`. |
| No app targets at all | The app namespace is missing, or its pods lack the `prometheus.io/*` annotations. `kubectl -n citycare-<env> get pods -o yaml \| grep prometheus.io` |
| `mysqld-exporter`: `mysql_up 0`, log says `Access denied` | The exporter user is missing or has an old password. Run `k3s/<env>/deploy.sh`: it recreates the user from the Secret / SSM. |
| No logs in Grafana | `kubectl -n monitoring logs deploy/alloy`. A 429 from Loki means the ingestion limit (`config/loki.yaml`). |
| PROD alert email does not arrive | `kubectl -n monitoring logs deploy/alertmanager \| grep -i sns`. `AccessDenied` on AssumeRole: role-alert must trust the node role (Terraform `prod/iam.tf`). Check that the SNS email subscription is confirmed. |
| Grafana shows an old dashboard | Dashboards reload from the ConfigMap within about 1 minute of `deploy.sh`. Edits made in the UI are not saved: change the JSON in `dashboards/`. |
| `deploy.sh prod`: `grafana-admin-password is missing` | Run `infra/scripts/prod-secrets.sh` (it creates only missing parameters). |

## Remove

```bash
kubectl delete namespace monitoring monitoring-host
kubectl delete clusterrole,clusterrolebinding citycare-prometheus citycare-kube-state-metrics citycare-alloy
```

This deletes the metrics and logs history (the `local-path` volumes). The app and its exporters are not affected.
