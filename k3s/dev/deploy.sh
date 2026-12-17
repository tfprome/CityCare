#!/usr/bin/env bash
# Deploy CityCare to the DEV k3s cluster in one command.
#
#   ./deploy.sh                    deploy or update; safe to run again at any time
#   ./deploy.sh --reimport         re-copy the app images from Docker into k3s and restart the apps
#                                  (use after `docker compose build`)
#   ./deploy.sh --rotate-secrets   generate a new JWT_SECRET and INTERNAL_API_KEY and restart the apps
#                                  (everyone is logged out)
#
# Secrets: no secret value is stored in this repository. Missing Secrets are generated here with
# openssl and passed to kubectl through a pipe: never written to disk, never printed, never on a
# command line. Existing Secrets are kept, because the database volumes were initialised with them.
#
# Env overrides: IMAGE_PREFIX (default "citycare-hcm-"), IMAGE_TAG (default "latest").
set -euo pipefail
cd "$(dirname "$0")"

NS=citycare-dev
IMAGE_PREFIX=${IMAGE_PREFIX:-citycare-hcm-}
IMAGE_TAG=${IMAGE_TAG:-latest}
APPS=(auth-service patient-service appointment-service billing-service notification-service api-gateway frontend)
REIMPORT=false
ROTATE=false

for arg in "$@"; do
  case "$arg" in
    --reimport) REIMPORT=true ;;
    --rotate-secrets) ROTATE=true ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) echo "Unknown option: $arg (see --help)" >&2; exit 2 ;;
  esac
done

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- 1. preflight
step "Checking tools and cluster"
for tool in kubectl docker openssl base64 sed; do
  command -v "$tool" >/dev/null || die "'$tool' is not installed"
done
kubectl cluster-info >/dev/null 2>&1 || die "kubectl cannot reach the cluster (context: $(kubectl config current-context 2>/dev/null || echo none))"
echo "cluster: $(kubectl config current-context), node(s): $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}')"

# ---------------------------------------------------------------- 2. images
# k3s runs its own containerd and cannot see Docker's images, so they are copied in.
# The database, broker and mail images are loaded the same way, one at a time and with retries,
# before anything is applied: four parallel pulls by kubelet overload a flaky DNS (on the Vagrant VM
# mongo failed with "lookup ...: Try again"). The manifests use IfNotPresent, so nothing is pulled later.
step "Making sure the images are in k3s"
node_images=$(kubectl get nodes -o jsonpath='{range .items[*].status.images[*]}{range .names[*]}{@}{"\n"}{end}{end}')
in_k3s() { grep -qxF -e "$1" -e "docker.io/library/$1" -e "docker.io/$1" <<<"$node_images"; }

# Pulls an image with Docker, retrying with a growing pause.
pull() {
  local attempt
  for attempt in 1 2 3 4 5; do
    echo "pull    $1 (attempt $attempt/5)"
    docker pull --quiet "$1" >/dev/null && return 0
    sleep $((attempt * 10))
  done
  die "could not pull $1 after 5 attempts. Check DNS and internet access: nslookup registry-1.docker.io"
}

to_import=()
mapfile -t INFRA_IMAGES < <(sed -nE 's/^[[:space:]]*image:[[:space:]]*([^[:space:]]+)[[:space:]]*$/\1/p' 1[0-4]-*.yaml | sort -u)
((${#INFRA_IMAGES[@]})) || die "no images found in 10-14*.yaml"
for img in "${INFRA_IMAGES[@]}"; do
  if in_k3s "$img"; then echo "ok      $img"; continue; fi
  docker image inspect "$img" >/dev/null 2>&1 || pull "$img"
  to_import+=("$img")
done

for app in "${APPS[@]}"; do
  img="${IMAGE_PREFIX}${app}:${IMAGE_TAG}"
  docker image inspect "$img" >/dev/null 2>&1 \
    || die "image $img is not in Docker. Build it first, from the repo root: docker compose build $app"
  if $REIMPORT || ! in_k3s "$img"; then to_import+=("$img"); else echo "ok      $img"; fi
done

if ((${#to_import[@]})); then
  command -v k3s >/dev/null || die "k3s is not installed on this machine, cannot import images"
  echo "Importing ${#to_import[@]} image(s) into k3s (needs sudo)..."
  # Jenkins has a NOPASSWD sudoers rule for exactly this command (vagrant/provision/50-jenkins.sh),
  # so it must not be asked for a password; a person is asked once.
  if sudo -n -l k3s ctr images import - >/dev/null 2>&1; then SUDO=(sudo -n); else SUDO=(sudo); sudo -v; fi
  for img in "${to_import[@]}"; do
    echo "import  $img"
    docker save "$img" | "${SUDO[@]}" k3s ctr images import - >/dev/null
  done
fi

# Applies a manifest, swapping the image name when IMAGE_PREFIX / IMAGE_TAG are overridden.
apply() {
  for f in "$@"; do
    sed -E "s#image: citycare-hcm-([a-z-]+):latest#image: ${IMAGE_PREFIX}\1:${IMAGE_TAG}#" "$f" | kubectl apply -f -
  done
}

# ---------------------------------------------------------------- 3. namespace
step "Namespace"
apply 00-namespace.yaml

# ---------------------------------------------------------------- 4. secrets
step "Secrets"
rand() { openssl rand -hex "$1"; }
secret_exists() { kubectl -n "$NS" get secret "$1" >/dev/null 2>&1; }
secret_key() { kubectl -n "$NS" get secret "$1" -o jsonpath="{.data.$2}" | base64 -d; }

# Reads KEY=value lines on stdin and applies them as Secret <name>.
put_secret() {
  kubectl -n "$NS" create secret generic "$1" --from-env-file=/dev/stdin --dry-run=client -o yaml \
    | kubectl label --local -f - -o yaml app.kubernetes.io/part-of=citycare environment=dev \
    | kubectl apply -f - | sed 's/^/        /'
}

# Root secrets: generated once, then kept.
if secret_exists mongo-admin; then echo "keep    mongo-admin"; else
  printf '%s\n' "MONGO_INITDB_ROOT_USERNAME=root" "MONGO_INITDB_ROOT_PASSWORD=$(rand 24)" \
    "AUTH_DB_PASSWORD=$(rand 24)" "PATIENT_DB_PASSWORD=$(rand 24)" "NOTIFICATION_DB_PASSWORD=$(rand 24)" \
    | put_secret mongo-admin
fi
if secret_exists mysql-admin; then echo "keep    mysql-admin"; else
  printf '%s\n' "MYSQL_ROOT_PASSWORD=$(rand 24)" "APPOINTMENT_DB_PASSWORD=$(rand 24)" "BILLING_DB_PASSWORD=$(rand 24)" \
    | put_secret mysql-admin
fi
if secret_exists rabbitmq; then echo "keep    rabbitmq"; else
  printf '%s\n' "RABBITMQ_DEFAULT_USER=hcm" "RABBITMQ_DEFAULT_PASS=$(rand 24)" | put_secret rabbitmq
fi
if secret_exists app-shared && ! $ROTATE; then echo "keep    app-shared"; else
  printf '%s\n' "JWT_SECRET=$(rand 32)" "INTERNAL_API_KEY=$(rand 32)" | put_secret app-shared
fi
# Read-only monitoring users for the database exporters (14-db-exporters.yaml).
if secret_exists db-exporters; then echo "keep    db-exporters"; else
  printf '%s\n' "MYSQL_EXPORTER_PASSWORD=$(rand 24)" "MONGO_EXPORTER_PASSWORD=$(rand 24)" | put_secret db-exporters
fi

# Per-service secrets: built from the root secrets above, so they always match. Each service
# gets only its own database user and the broker URL.
amqp="amqp://$(secret_key rabbitmq RABBITMQ_DEFAULT_USER):$(secret_key rabbitmq RABBITMQ_DEFAULT_PASS)@rabbitmq:5672"
mongo_uri() { echo "mongodb://$1:$(secret_key mongo-admin "$2")@mongo:27017/$3?authSource=$3"; }
mysql_uri() { echo "mysql://$1:$(secret_key mysql-admin "$2")@mysql:3306/$3"; }

printf '%s\n' "MONGO_URI=$(mongo_uri auth_svc AUTH_DB_PASSWORD hcm_auth)" "RABBITMQ_URL=$amqp" | put_secret auth-service
printf '%s\n' "MONGO_URI=$(mongo_uri patient_svc PATIENT_DB_PASSWORD hcm_patients)" "RABBITMQ_URL=$amqp" | put_secret patient-service
printf '%s\n' "MONGO_URI=$(mongo_uri notification_svc NOTIFICATION_DB_PASSWORD hcm_notifications)" "RABBITMQ_URL=$amqp" | put_secret notification-service
printf '%s\n' "MYSQL_URI=$(mysql_uri appointment_svc APPOINTMENT_DB_PASSWORD hcm_appointments)" "RABBITMQ_URL=$amqp" | put_secret appointment-service
printf '%s\n' "MYSQL_URI=$(mysql_uri billing_svc BILLING_DB_PASSWORD hcm_billing)" "RABBITMQ_URL=$amqp" | put_secret billing-service
unset amqp

# ---------------------------------------------------------------- 5. infrastructure
step "Databases, broker and mail catcher"
apply 10-mongo.yaml 11-mysql.yaml 12-rabbitmq.yaml 13-mailhog.yaml
for sts in mongo mysql rabbitmq; do kubectl -n "$NS" rollout status "statefulset/$sts" --timeout=300s; done
kubectl -n "$NS" rollout status deployment/mailhog --timeout=120s

# The database init scripts run only on an empty volume, so the exporters' users are made here, on every
# run: created if missing, password and rights reset to match Secret db-exporters. The new password goes
# in on stdin; the root password is read inside the container from its own environment.
step "Database monitoring users and exporters"
printf '%s\n' \
  "CREATE USER IF NOT EXISTS 'exporter'@'%' IDENTIFIED BY '$(secret_key db-exporters MYSQL_EXPORTER_PASSWORD)' WITH MAX_USER_CONNECTIONS 3;" \
  "ALTER USER 'exporter'@'%' IDENTIFIED BY '$(secret_key db-exporters MYSQL_EXPORTER_PASSWORD)' WITH MAX_USER_CONNECTIONS 3;" \
  "GRANT PROCESS, REPLICATION CLIENT ON *.* TO 'exporter'@'%';" \
  "GRANT SELECT ON performance_schema.* TO 'exporter'@'%';" \
  | kubectl -n "$NS" exec -i mysql-0 -c mysql -- sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot -h127.0.0.1 --protocol=TCP' \
  || die "could not create the MySQL exporter user"
echo "mysql   exporter user ok"
printf '%s\n' \
  "const pwd = '$(secret_key db-exporters MONGO_EXPORTER_PASSWORD)';" \
  "const admin = connect('mongodb://127.0.0.1:27017/admin');" \
  "admin.auth(process.env.MONGO_INITDB_ROOT_USERNAME, process.env.MONGO_INITDB_ROOT_PASSWORD);" \
  "const roles = [{ role: 'clusterMonitor', db: 'admin' }, { role: 'read', db: 'local' }];" \
  "if (admin.getUser('exporter')) admin.updateUser('exporter', { pwd, roles }); else admin.createUser({ user: 'exporter', pwd, roles });" \
  | kubectl -n "$NS" exec -i mongo-0 -c mongo -- mongosh --quiet --nodb --norc --file /dev/stdin \
  || die "could not create the MongoDB exporter user"
echo "mongo   exporter user ok"
apply 14-db-exporters.yaml

# ---------------------------------------------------------------- 6. applications
step "Applications, ingress and network policies"
apply 2*-*.yaml 30-*.yaml 31-*.yaml 40-ingress.yaml 50-network-policies.yaml

if $REIMPORT || $ROTATE; then
  echo "Restarting apps to pick up new images / secrets"
  for app in "${APPS[@]}"; do kubectl -n "$NS" rollout restart "deployment/$app"; done
fi

failed=()
for app in "${APPS[@]}"; do
  kubectl -n "$NS" rollout status "deployment/$app" --timeout=300s || failed+=("$app")
done

# ---------------------------------------------------------------- 7. summary
step "Status"
kubectl -n "$NS" get pods -o wide
if ((${#failed[@]})); then
  echo
  echo "Not ready: ${failed[*]}"
  echo "Look at: kubectl -n $NS describe pod -l app.kubernetes.io/name=${failed[0]}"
  echo "         kubectl -n $NS logs deploy/${failed[0]}"
  exit 1
fi
node_ip=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
cat <<EOF

CityCare DEV is up:  http://$node_ip   (the WSL IP; it changes when WSL restarts)
API health:          curl -s http://$node_ip/api/health
Mail inbox:          kubectl -n $NS port-forward svc/mailhog 8025:8025     -> http://localhost:8025
RabbitMQ UI:         kubectl -n $NS port-forward svc/rabbitmq 15672:15672  -> http://localhost:15672
Monitoring:          k3s/monitoring/deploy.sh dev (once; it is not part of the app deploy)
EOF
