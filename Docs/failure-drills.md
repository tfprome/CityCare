# Failure drills (recovery times)

Redmine **#661117** · WBS 4.1.3 · BRD BR-06.4 ("failure drills shall prove recovery from: a killed service pod, a killed RabbitMQ, a node restart, and the daily stop and start").
The drills are the script `k3s/prod/failure-drills.sh`. Each drill gives two numbers: the **measured recovery time** and the **data lost**. The data is measured as exact database counts before and after. What each failure *could* lose is stated in §5.
Losing the data itself (a dropped database, a lost disk) is the restore rehearsal: #661116, `Docs/restore-rehearsal.md`.

## 1. The drills

| Drill | The fault | What must happen by itself | BR-06.4 |
|---|---|---|---|
| `pod` | `kubectl delete pod` of one service (default `appointment-service`, any with `--app`) | The Deployment starts a new pod; it becomes Ready; `/api/health` is 200 again | a killed service pod |
| `rabbitmq` | `kubectl delete pod rabbitmq-0` | The StatefulSet starts a new `rabbitmq-0` on the same data; every service reconnects; the 4 durable queues are still there, each with a consumer | a killed RabbitMQ |
| `node` | `kubectl drain`, then `aws ec2 reboot-instances`, then `kubectl uncordon` | Node back with a new boot ID; every pod Ready; `/api/health` 200. `--no-drain`: a hard reboot (unplanned). `--no-reboot`: drain and uncordon only | a node restart ("drain node" in the WBS) |
| `stopstart` | `aws ec2 stop-instances`, then `start-instances`, as the schedule does at 19:00 and 09:00 | Same as `node`, on a new public IP. Timed from the start | the daily stop and start |
| `daily` | none: it reads the last real start | Times the 09:00 scheduled start, from EC2 `LaunchTime` to the last pod Ready, and checks that PROD is healthy now | the daily stop and start, in real use |

### What the design says should happen

- **Service pod:** the Deployment replaces the pod. With one replica, that service is down until the new pod is Ready, so `/api/health` answers 503 for that time. api-gateway and appointment-service can run 2 pods (HPA), but at rest they run 1.
- **RabbitMQ:** the Node.js services (auth, patient, appointment, billing) **exit on purpose** when their RabbitMQ connection drops (`services/*/src/lib/events.js`). Kubernetes restarts them, and they retry the connection for about 60 s. notification-service (Python) reconnects inside the process every 3 s. So the drill is expected to restart those 4 pods, and they show up in the report under "Pods restarted". If RabbitMQ takes longer than that to come back, those services crash again and wait in `CrashLoopBackOff`. The drill shows whether that happens and how much time it adds.
- **Queues and messages:** the exchange and the 4 queues are durable, messages are persistent, and RabbitMQ keeps its data on the EBS data volume. A message published before the fault is delivered after it.
- **Node drain and reboot:** the drain stops every pod cleanly. The databases get their 60 s for a clean shutdown. With `--no-drain` there is no clean pod shutdown: the OS stops the containers as it shuts down. The single node means **downtime is expected** (Technical Specification §7). What the drill proves is that recovery happens with no hand work, and how long it takes.
- **Stop and start:** like a reboot, plus a new public IP (no Elastic IP). k3s starts only after the data volume is mounted.

## 2. How to run them

From your PC, on a weekday before 18:30 (the backup) and outside pipeline runs:

```bash
k3s/prod/failure-drills.sh pod                       # appointment-service pod
k3s/prod/failure-drills.sh pod --app auth-service    # another service
k3s/prod/failure-drills.sh rabbitmq
k3s/prod/failure-drills.sh node                      # drain, reboot, uncordon
k3s/prod/failure-drills.sh node --no-drain           # hard reboot
k3s/prod/failure-drills.sh stopstart
k3s/prod/failure-drills.sh daily                     # no fault: the morning start, observed
k3s/prod/failure-drills.sh all                       # pod, rabbitmq, node
```

1. **Access:** the script opens the SSM tunnel and downloads the kubeconfig (`lib/access.sh`). For `node` and `stopstart`, it must own the tunnel, so close any tunnel you opened yourself.
2. **Rights:** `ec2 reboot-instances`, `stop-instances` and `start-instances` are tried with `--dry-run` first. A denied call stops the script before anything is broken.
3. **Confirm:** type `drill` (or pass `--yes`).
4. **Each drill** starts only when every Deployment and StatefulSet is Ready and `/api/health` is 200. A prober asks `/api/health` through Traefik every second, from the fault until recovery.
5. **Report:** `reports/failure-drills-<time>.md`: one table row per drill, a timeline for each one, the pods restarted, and for `rabbitmq` the queues before and after. Copy the rows into §4.

If the script stops in the middle, it uncordons the node it cordoned. If it stopped the instance, it prints the `start-instances` command.

### What is measured

| Column | Meaning |
|---|---|
| **Detected** | First `/api/health` answer that is not 200, after the fault. That is what a user and the health-alert CronJob would see |
| **Back** | The new pod is Ready (`pod`, `rabbitmq`), or the node is Ready with a new boot ID (`node`, `stopstart`) |
| **Recovered** | Every Deployment and StatefulSet in `citycare-prod` is Ready, then `/api/health` answers 200 three times in a row. **This is the recovery time** |
| **Down** | From the first to the last failed `/api/health`, and how many prober requests failed |
| **Data loss** | The exact row and document count of every table and collection in the 5 app databases, before and after the drill, read as root inside the database pods. A count that went down, or a table or collection that is gone, is a loss and **fails** the drill. New rows are not a loss. `rabbitmq` also counts the events the Node.js services could not publish (`cannot publish … not connected` in their logs). `daily` has no count from before the stop, so its data is covered by `stopstart` |

### Alerts to expect

These are not measured by the script. Note the ones that arrive in the Notes column.

| Drill | Expected |
|---|---|
| `pod` | Usually none. `ServiceDown` needs 1 minute down, and the health-alert CronJob needs two failures 20 s apart at its 5-minute check |
| `rabbitmq` | `RabbitMQDown` if it is down for more than 1 minute. `PodRestarting` only if a service restarts more than twice in 15 minutes (a crash loop) |
| `node`, `stopstart` | Monitoring may show its PROD targets down while the node reboots. The health-alert CronJob skips its first 10 minutes after boot, and `PodRestarting` is muted for 20 minutes after boot |

## 3. Pass or fail

A drill **passes** when everything is back by itself within 15 minutes, with no command typed: every workload is Ready, `/api/health` is 200, and **no table or collection has fewer rows than before**. For `rabbitmq`, all 4 queues must also exist and have a consumer again.
The script exits non-zero if any drill fails.

## 4. Results

From `reports/failure-drills-20261222-143158.md` and `failure-drills-20261224-091606.md`. Times are from the fault (`stopstart` and `daily`: from the start).

| Date | Drill | Fault | Detected | Back | Recovered | Down | Data loss | Result | Notes |
|---|---|---|---|---|---|---|---|---|---|
| 22 Dec | pod | `appointment-service` pod deleted | 1 s | 10 s | **14 s** | 6 s (3 of 7 failed) | none | PASS | |
| 22 Dec | rabbitmq | `rabbitmq-0` deleted | 1 s | 39 s | **53 s** | 42 s (15 of 21 failed) | none; 0 unpublished events in the logs | PASS | 4 services restarted, as designed; all 4 queues have a consumer after 63 s |
| 22 Dec | node | drain, reboot, uncordon | 4 s | 71 s | **152 s** | 140 s (69 of 76 failed) | none | PASS | |
| 22 Dec | stopstart | stop, then start | – | 49 s | **115 s** | 147 s (57 of 59 failed), including the stop | none | PASS | new public IP |
| 24 Dec | daily | the 09:00 scheduled start | – | – | **109 s** | – | not measured (see stopstart) | PASS | last service ready at 09:02:16 |

- **`daily`, 24 Dec:** the report prints 905 s. That is a second api-gateway pod, added by autoscaling at 09:15. All services were ready after 109 s.
- **`daily`, 22 Dec** (19,785 s) is not valid: the pods had been restarted by other work before the measurement.
- The "node Ready" time of `daily` is not usable: Kubernetes keeps the time from before the stop.
- Memory was not recorded during the drills.

## 5. Recovery time and possible data loss, per failure

This table is for the Recovery Plan. The recovery times come from §4. "Possible data loss" is what the design allows in the worst case. The drill measures what was actually lost.

| Failure | Recovers by itself | Recovery time (measured) | Data lost (measured) | Possible data loss (worst case) |
|---|---|---|---|---|
| A service pod dies | yes, the Deployment | 14 s | none | **No stored data.** The requests that were in flight to that service fail, and the user sees an error and tries again. Everything a service keeps is in MySQL or MongoDB |
| RabbitMQ dies | yes, the StatefulSet; the services restart and reconnect | 53 s | none | **No stored data, but events can be lost.** The queues are durable and messages are persistent, on the EBS data volume, so queued messages are kept. An event published in the seconds between the broker going away and the service noticing is lost: there are no publisher confirms. The database change stays without its follow-up. See the known risk below |
| The node restarts | yes, k3s starts at boot after the data volume | 152 s | none | **No stored data.** The databases are on the EBS data volume, and the drain shuts them down cleanly. Requests in flight fail |
| The daily stop and start | yes, every morning | 115 s and 109 s | none | **No stored data.** Committed writes are on the EBS data volume. The stop does not drain the node: kubelet has no graceful node shutdown set, so the OS stops the containers as it shuts down. If a database is cut off, MySQL (InnoDB redo log) and MongoDB (WiredTiger journal) recover committed data at the next start. Nothing is written while the server is stopped |
| A database or the disk is lost | no: `restore.sh` from the last backup | 163 s for two databases ([Restore rehearsal](restore-rehearsal.md)) | none, with a backup 66 s old | **Up to one working day** (RPO): everything since the 18:30 backup |

### Known risk: events lost while RabbitMQ is down

The services publish events without publisher confirms (`services/*/src/lib/events.js`). When the connection drops, a service exits and its requests fail, so no new work starts. But an event published just before the service notices is lost. The database write that came before it is kept. What that means:

| Event lost | Effect | Repaired by itself? |
|---|---|---|
| `user.registered`, `user.status_changed` → appointment-service | The doctor is missing or stale in the doctor list | **Yes**: appointment-service syncs the doctors from auth-service at start and every 5 minutes (`doctors.syncFromAuth`) |
| `user.registered` → patient-service | No patient profile for the new user | No |
| `appointment.completed` → billing-service | No invoice for that visit | No |
| `user.registered`, `appointment.*`, `invoice.created`, `invoice.paid`, `payment.failed` → notification-service | The email is not sent | No (it is a notification only) |

The drill counts the `cannot publish` errors in the logs. An event lost on a dead connection leaves no log line, though, so the real number can be higher.
The fix is a follow-up, not part of this task: publisher confirms with a retry buffer, or an outbox table, plus a reconciliation job for invoices.
