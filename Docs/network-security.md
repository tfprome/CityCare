# NetworkPolicies, securityContext and ServiceAccounts

Redmine **#661120** · WBS 4.2.2 · acceptance: "Blocked traffic test passes".
The test is the script `k3s/prod/check-network.sh`. Its tables go in §4.

## 1. NetworkPolicies (`k3s/prod/50-network-policies.yaml`)

Every pod in `citycare-prod` refuses incoming traffic (`default-deny-ingress`). Each further policy opens one path the application needs, on one port.

| To (port) | Allowed from |
|---|---|
| frontend (80) | Traefik (kube-system) only |
| api-gateway (8000) | frontend |
| auth-service (4001), patient-service (4002) | api-gateway, appointment-service |
| appointment-service (4003) | api-gateway, billing-service, notification-service |
| billing-service (4004), notification-service (5000) | api-gateway |
| mongo (27017) | auth-, patient-, notification-service, mongodb-exporter, db-backup |
| mysql (3306) | appointment-, billing-service, mysqld-exporter, db-backup, data-extract |
| rabbitmq (5672) | the five services |
| mailhog (1025) | notification-service |
| /metrics ports | Prometheus (namespace monitoring) |

So the gateway reaches only the services, and each service reaches only its own database. A pod without one of these labels reaches nothing.

## 2. securityContext

| Pods | Settings |
|---|---|
| api-gateway, the five services, mailhog, the exporters, the backup/restore/health-alert/data-extract Jobs | non-root user, `allowPrivilegeEscalation: false`, all capabilities dropped, read-only root filesystem (`emptyDir` for `/tmp`), seccomp `RuntimeDefault` |
| frontend (**exception**) | The same, but nginx starts as root and keeps 4 capabilities (CHOWN, SETUID, SETGID, NET_BIND_SERVICE) |
| mongo, mysql, rabbitmq (**changed in #661120**) | The same. They now run as their image's own user **999** instead of starting as root and switching (`gosu`). The data directories on the node already belong to 999 (`user_data`). The root filesystem is read-only; MySQL gets `emptyDir`s for `/var/run/mysqld` and `/tmp`, MongoDB and RabbitMQ one for `/tmp` (the only places they write outside the volume) |

On the first deploy of this change, `deploy.sh` checks whether the old database containers, which still run as root, have files under their data directory not owned by 999. If so, it gives those files to 999 before the new pods start. On volumes from the old entrypoints that number is normally 0.

## 3. ServiceAccounts

- **No token mounted:** `automountServiceAccountToken: false` on every pod, so a compromised container holds no Kubernetes credential.
- **The only exception is the health-alert Job.** It has its own ServiceAccount, and its Role allows `get` and `patch` on its own ConfigMap `health-alert-state` and nothing else.
- **db-backup** has its own ServiceAccount with no rights and no token. It reaches S3 through the node role (`role-backup`), not through Kubernetes.
- **data-extract** has its own ServiceAccount with no rights and no token. It reaches S3 and the Databricks token through the node role (`role-export`).
- **`default`** has no rights beyond the API discovery every identity has.

## 4. The blocked-traffic test

```bash
k3s/prod/check-network.sh          # from the PC, a weekday; ~1 minute
```

1. **Traffic:**
   - **Probe pods:** one short-lived probe pod per source (frontend, api-gateway, the five services, and an "intruder" with no app label). Each has the source's labels, so the policies treat it exactly like that pod.
   - **Connections:** each probe opens a TCP connection to every Service port. The result must be **open** where §1 allows it and **blocked** everywhere else: 88 connections.
   - **Probe safety:** the probes are never Ready, so no Service sends them real traffic. They run as user 999 with no capabilities and are deleted at the end.
2. **Pods:** the settings of §2, read from every running pod.
3. **ServiceAccounts:** what each one may do in the Kubernetes API (`kubectl auth can-i --list`).

The targets have to be up for the "open" rows; every target except the frontend has at least one. A blocked connection is rejected at once by k3s's policy controller, not dropped, so the test is quick.

### Tests before PROD (22 Dec 2026)

| Test | Result |
|---|---|
| The real `50-network-policies.yaml` in a throwaway namespace on the local k3s, one listener per Service, `check-network.sh` against it | **88 of 88** traffic checks as expected (open on exactly the allowed paths, blocked everywhere else, the "intruder" blocked everywhere) |
| A hardened test pod and the real health-alert Role in that namespace | PASS (pod settings; health-alert: only `get, patch` on `health-alert-state`). The unhardened listener pods FAIL, as they should |
| mysql:8.4, mongo:7, rabbitmq:3.13 in Docker as user 999, no capabilities, read-only root, `/tmp` (and `/run/mysqld`) as tmpfs: first start on an empty volume, and a restart on existing data | all start and answer; `CapEff` 0; the RabbitMQ users survive the restart |
| The ownership fix in `deploy.sh` against a MySQL container started the old way, with root-owned files added | gives the 3 files to 999; a second run does nothing |
| `kubectl apply --dry-run=server` of the three changed database manifests | valid |

### PROD

23 Dec 2026, `k3s/prod/check-network.sh`: **100 of 104 checks PASS** (`reports/network-20261223-094423.md`). **All traffic checks passed.** The other 4:

| Failed check | Reason | Risk and action |
|---|---|---|
| Pod `frontend`: not set to run as non-root | The standard nginx image starts as root | **Open finding.** Limited by a read-only filesystem, no privilege escalation and only 4 capabilities. Fix: an unprivileged nginx image |
| ServiceAccounts `db-backup`, `default`, `health-alert`: may read `clustertrustbundles` | Kubernetes gives this right to every ServiceAccount (built-in role `system:cluster-trust-bundle-discovery`, checked on 24 Dec). The script does not expect it yet | None from our setup: these are public certificates, and the pods of `db-backup` and `default` have no token |
