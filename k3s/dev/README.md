# CityCare on k3s: DEV environment

These are the Kubernetes manifests for running CityCare on the DEV k3s cluster. Everything runs in the namespace `citycare-dev`.

The DEV cluster is the Vagrant VM `citycare-dev` (192.168.56.50), built from the `Vagrantfile` in the repo root: see [DEV VM](#dev-vm). The k3s in WSL still works with the same commands.

**No secret is stored in this folder or anywhere in git.** `deploy.sh` generates the secrets on the cluster the first time it runs.

## Quick start

**Jenkins creates DEV and keeps it up to date** (`ci/Jenkinsfile`, see `ci/README.md`): a commit to a service replaces only that service; when DEV is missing or incomplete, on the first build, or when these manifests change, Jenkins deletes DEV and runs `deploy.sh` again from scratch (DEV data is reset). The steps below are for running it by hand (for example on WSL).

```bash
# 1. Build the images once, from the repo root. They come out as citycare-hcm-<service>:latest.
docker compose build

# 2. Deploy. Asks for sudo once, to copy the images from Docker into k3s.
./k3s/dev/deploy.sh

# 3. Open the app
#    http://<WSL IP>   (deploy.sh prints it; `hostname -I` in WSL shows it too)
```

Demo logins come from `services/auth-service/src/seed.js`: `admin@hcm.local` / `admin123`, and the doctors use `doctor123`. See [Known issues](#known-issues).

| Command | What it does |
|---|---|
| `./deploy.sh` | Deploys or updates everything. Safe to run any number of times. |
| `./deploy.sh --reimport` | Run after `docker compose build`: copies the new images into k3s and restarts the apps. |
| `./deploy.sh --rotate-secrets` | Generates a new `JWT_SECRET` and `INTERNAL_API_KEY` and restarts the apps. This logs everyone out. |
| `./destroy.sh` | Deletes the namespace: every pod, Secret and **database volume**. |

## DEV VM

One `vagrant up` (from the repo root, in PowerShell) builds the VM with Docker, k3s, Trivy, gitleaks and Jenkins. Jenkins is installed and configured as code (admin user, plugins, credentials) with **no job**, so nothing builds on its own.

```powershell
cd C:\WINDOWS\system32\vagrant; vagrant halt     # the old lab VM uses the same IP: stop it first
cd <repo root>
$env:JENKINS_ADMIN_PASSWORD = '<optional, generated if empty>'
# optional, saved as Jenkins credentials for later: $env:GITHUB_USER, $env:GITHUB_TOKEN, $env:CITYCARE_SMOKE_PASSWORD
vagrant up
```

| What | Where |
|---|---|
| Jenkins | http://192.168.56.50:8080 (user `admin`) |
| CityCare | http://192.168.56.50 (after a deploy: `vagrant ssh` then `docker compose build` and `bash k3s/dev/deploy.sh` from `/vagrant`) |
| kubectl | `vagrant ssh -c "kubectl -n citycare-dev get pods"` |
| Size | 8 GB / 4 CPUs; override with `$env:CITYCARE_VM_MEMORY` (MB) and `$env:CITYCARE_VM_CPUS` |

The setup lives in `vagrant/provision/*.sh` and is safe to re-run with `vagrant provision`. `vagrant destroy -f` followed by `vagrant up` rebuilds everything from code. A change to the VM settings in the `Vagrantfile` (memory, CPUs, DNS) needs `vagrant halt` then `vagrant up`; the VM and its data are kept.

## Files

| File | Contents |
|---|---|
| `00-namespace.yaml` | Namespace `citycare-dev`. Pod Security `baseline` is enforced and `restricted` is reported as warnings. |
| `10-mongo.yaml` | MongoDB 7 (StatefulSet, 2 Gi). Its init script creates one `readWrite` user per database. |
| `11-mysql.yaml` | MySQL 8.4 (StatefulSet, 2 Gi). Its init script creates one database and one user per service. |
| `12-rabbitmq.yaml` | RabbitMQ 3.13 (StatefulSet, 1 Gi). |
| `13-mailhog.yaml` | MailHog catches every email sent in DEV, including the monitoring alerts. |
| `14-db-exporters.yaml` | mysqld-exporter and mongodb-exporter for Prometheus (`k3s/monitoring`). `deploy.sh` creates their read-only `exporter` users in MySQL and MongoDB on every run. |
| `20`–`24-*.yaml` | The five business services. Each file holds a ConfigMap with non-secret settings, a Deployment and a Service. |
| `30-api-gateway.yaml` | API gateway. It has no secrets. |
| `31-frontend.yaml` | nginx serving the React app. It also proxies `/api/` to the gateway. |
| `40-ingress.yaml` | The **only** entry from outside: Traefik → frontend, on the node (WSL) IP, any hostname. |
| `50-network-policies.yaml` | Denies all traffic by default, then opens one rule for each path the app uses. |

## How secrets work

`deploy.sh` makes sure these Secrets exist in `citycare-dev`:

| Secret | Contains | Mounted into | Created |
|---|---|---|---|
| `mongo-admin` | Mongo root password and one password per service user | mongo | once, then kept |
| `mysql-admin` | MySQL root password and one password per service user | mysql | once, then kept |
| `rabbitmq` | Broker user and password | rabbitmq | once, then kept |
| `app-shared` | `JWT_SECRET`, `INTERNAL_API_KEY` | the 5 business services | once; new values with `--rotate-secrets` |
| `auth-service`, `patient-service`, `notification-service` | `MONGO_URI` for that service's own DB user, `RABBITMQ_URL` | that service only | rebuilt from the secrets above on every run |
| `appointment-service`, `billing-service` | `MYSQL_URI` for that service's own DB user, `RABBITMQ_URL` | that service only | rebuilt on every run |
| `db-exporters` | Passwords of the read-only `exporter` users (MySQL: PROCESS, REPLICATION CLIENT, SELECT on performance_schema; MongoDB: clusterMonitor) | the 2 exporters | once, then kept |

- **How values are made:** values come from `openssl rand -hex`. They go to `kubectl` through a pipe, so they are never written to a file, printed, or put on a command line.
- **Why existing Secrets are kept:** the database volumes are initialised with the first passwords, so changing them would lock the services out. To start over with new database passwords, run `./destroy.sh` and then `./deploy.sh`. This also wipes the data.
- **Least privilege:** each service connects with its own database user, which can only reach its own database. For example, `auth_svc` can only use `hcm_auth`. The api-gateway and frontend get no secrets at all.
- **Reading a value while debugging:**
  ```bash
  kubectl -n citycare-dev get secret app-shared -o jsonpath='{.data.JWT_SECRET}' | base64 -d
  ```

## What is reachable

- **From outside:** only `http://<WSL IP>` (port 80), through Traefik. The WSL IP changes when WSL restarts; `deploy.sh` prints the current one. The API is reached through the frontend at `/api/...`.
- **Inside the cluster:** everything else is `ClusterIP`. The NetworkPolicies allow only these paths:

  | Path | Port |
  |---|---|
  | Traefik → frontend | 80 |
  | frontend → api-gateway | 8000 |
  | api-gateway → each service | |
  | appointment → auth, patient | |
  | billing, notification → appointment | |
  | auth, patient, notification → mongo | |
  | appointment, billing → mysql | |
  | all 5 services → rabbitmq | |
  | notification → mailhog | |

- **Admin UIs:** use a port-forward. They are never exposed:
  ```bash
  kubectl -n citycare-dev port-forward svc/mailhog 8025:8025      # http://localhost:8025
  kubectl -n citycare-dev port-forward svc/rabbitmq 15672:15672   # http://localhost:15672
  ```
  The RabbitMQ login is in the `rabbitmq` Secret.

## Checking it works

```bash
kubectl -n citycare-dev get pods                  # everything Running, READY 1/1
curl -s http://$(hostname -I | cut -d" " -f1)/api/health   # every service "ok"
kubectl -n citycare-dev logs deploy/auth-service  # logs of one service
```

Rollback without downtime is shown by a timed drill. It releases a broken appointment-service under synthetic traffic, then runs `kubectl rollout undo`. Run `make drill-rollback` from the repo root; see [ci/README.md](../../ci/README.md#rollback-drill-dev).

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| `ErrImagePull` / `ImagePullBackOff` | The image is not in k3s. Run `./deploy.sh --reimport`. |
| A service is stuck `0/1` and its logs say "authentication failed" | The Secrets were recreated, but the database volume still has the old passwords. Run `./destroy.sh` and then `./deploy.sh`. |
| The app does not open at the WSL IP | Check the IP is current (`hostname -I`), that `kubectl -n kube-system get svc traefik` shows it as EXTERNAL-IP, and that no other Ingress in the cluster also claims `/` without a host. |
| Code changed but the old version is still running | Run `docker compose build <service>`, then `./deploy.sh --reimport`. |

## Known issues

- **Demo passwords in code:** the demo login passwords (`admin123`, `reception123`, `doctor123`) are hardcoded in `services/auth-service/src/seed.js`. They will move to a generated Secret with WBS task 2.3.4.
- **Frontend runs as root:** the frontend uses the stock nginx image, which starts as root. It runs with a read-only filesystem and only the capabilities nginx needs. The follow-up is to switch to an unprivileged nginx image.
- **Egress is not restricted:** only incoming traffic is restricted. Outgoing traffic is open.
- **`ErrImagePull` with `lookup ...: Try again`:** the VM's DNS dropped a lookup while images were downloading. The `Vagrantfile` makes the VM resolve DNS through Windows (`natdnshostresolver1`), and `deploy.sh` loads the mongo, mysql, rabbitmq and mailhog images one at a time with retries before it applies anything. If it still happens, check `nslookup registry-1.docker.io` in the VM and run `deploy.sh` again.
