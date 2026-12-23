#!/usr/bin/env bash
# Deploy CityCare to the PROD k3s node on AWS in one command. Safe to run again at any time.
#
#   ./deploy.sh --tag <sha>                 deploy every service at that commit SHA (ECR tag)
#   ./deploy.sh --tag <sha> --only <a,b>    change only those services' images; the others keep theirs
#   ./deploy.sh --images <file>             deploy every service at the digest in <file>: a rebuild, where the
#                                           services come from different commits (infra/scripts/prod-up.sh)
#   ./deploy.sh                             re-apply everything and keep the images that are running
#   ./deploy.sh --refresh-kubeconfig        accepted for old notes; the kubeconfig is now downloaded on every run
#
# Jenkins runs this ON the node through SSM Run Command (k3s/prod/node-run.sh, CITYCARE_ON_NODE=1):
# then kubectl uses the local k3s and AWS calls use the node role, with no tunnel (lib/access.sh).
#
# How it reaches the cluster from a PC: no port is open on the server. The k3s API is forwarded through
# SSM Session Manager to 127.0.0.1:$PROD_K8S_PORT (16443, so it never clashes with a local k3s on 6443).
# The tunnel is opened here if it is not already up (and then closed when the script ends); an open
# tunnel, for example from ci/scripts/deploy-prod.sh, is reused and left open. See lib/access.sh.
#
# Secrets: read from SSM Parameter Store (/trainee-<id>/citycare/*, created by infra/scripts/prod-secrets.sh)
# into shell variables, then written as Kubernetes Secrets through a pipe. Never printed, never on
# a command line, never on disk. SSM is the source of truth: the Secrets are rebuilt on every run.
#
# Images: PROD runs <account>.dkr.ecr.<region>.amazonaws.com/trainee-<id>-citycare-ecr-<app>@sha256:<digest>,
# the same build that passed DEV. The kubelet pulls with the node role (ecr-credential-provider).
#
# Instance ID and role ARNs (alert, backup): from the env, else `terraform output`, else the naming rule
# (lib/access.sh).
# Needs: aws (v2) + session-manager-plugin, kubectl, curl; terraform is optional.
# Env overrides: TRAINEE_ID (30256), AWS_REGION (us-east-1), PROD_K8S_PORT (16443),
#   PROD_KUBECONFIG (~/.kube/citycare-prod.yaml), TF_DIR (infra/terraform/prod),
#   INSTANCE_ID, ALERT_ROLE_ARN, SNS_TOPIC_ARN, BACKUP_ROLE_ARN, EXPORT_ROLE_ARN.
set -euo pipefail
shopt -s lastpipe # `printf ... | put_secret` runs put_secret in this shell, so CHANGED_SECRETS is kept
CALLER_DIR=$PWD
cd "$(dirname "$0")"
# shellcheck source=lib/access.sh
source lib/access.sh

NS=citycare-prod
PARAM_PATH="/trainee-${TRAINEE_ID}/citycare"
APPS=(auth-service patient-service appointment-service billing-service notification-service api-gateway frontend)
STATEFULSETS=(mongo mysql rabbitmq)
TAG=""
ONLY=""
IMAGES_FILE=""

usage() { sed -n '2,27p' "$0"; }
while (($#)); do
  case "$1" in
    --tag) TAG=${2:-}; shift 2 ;;
    --only) ONLY=${2:-}; shift 2 ;;
    --images) IMAGES_FILE=${2:-}; [[ -n $IMAGES_FILE ]] || { echo "--images needs a file" >&2; exit 2; }; shift 2 ;;
    --refresh-kubeconfig) shift ;;  # no-op: prod_kubeconfig always downloads it
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
done

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ -z $TAG || $TAG =~ ^[0-9a-f]{7,40}$ ]] || die "--tag must be a commit SHA (7-40 hex characters), got '$TAG'"
declare -A SELECTED=()
if [[ -n $ONLY ]]; then
  [[ -n $TAG ]] || die "--only needs --tag"
  IFS=, read -r -a only_list <<<"$ONLY"
  ((${#only_list[@]})) || die "--only needs at least one service"
  for app in "${only_list[@]}"; do
    [[ " ${APPS[*]} " == *" $app "* ]] || die "--only: '$app' is not one of: ${APPS[*]}"
    SELECTED[$app]=1
  done
fi

declare -A WANTED=()
if [[ -n $IMAGES_FILE ]]; then
  [[ -z $TAG && -z $ONLY ]] || die "--images cannot be combined with --tag or --only"
  [[ $IMAGES_FILE == /* ]] || IMAGES_FILE="$CALLER_DIR/$IMAGES_FILE"
  [[ -r $IMAGES_FILE ]] || die "--images: cannot read $IMAGES_FILE"
  while read -r app digest _; do
    [[ -n $app && $app != commit && $app != "#"* ]] || continue
    [[ " ${APPS[*]} " == *" $app "* ]] || die "--images: '$app' is not one of: ${APPS[*]}"
    [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || die "--images: $app has no valid digest"
    WANTED[$app]=$digest
  done < "$IMAGES_FILE"
  for app in "${APPS[@]}"; do [[ -n ${WANTED[$app]:-} ]] || die "--images: $app is missing in $IMAGES_FILE"; done
fi

# ---------------------------------------------------------------- 1. preflight
step "Checking tools and AWS"
for tool in curl base64 sed; do
  command -v "$tool" >/dev/null || die "'$tool' is not installed"
done
prod_resolve

# ---------------------------------------------------------------- 2. cluster access
step "Cluster access through SSM (127.0.0.1:$PROD_K8S_PORT)"
trap prod_close_tunnel EXIT
prod_open_tunnel
prod_kubeconfig

# ---------------------------------------------------------------- 3. images
step "Images (ECR, by digest)"
declare -A IMAGE
current_image() {
  kubectl -n "$NS" get deployment "$1" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true
}
for app in "${APPS[@]}"; do
  repo="${PREFIX}-ecr-${app}"
  if [[ -n $IMAGES_FILE ]]; then
    digest=${WANTED[$app]}
    aws ecr describe-images --repository-name "$repo" --image-ids "imageDigest=$digest" >/dev/null 2>&1 \
      || die "$repo has no image $digest"
    IMAGE[$app]="${REGISTRY}/${repo}@${digest}"
    echo "listed  $app  $digest"
  elif [[ -n $TAG && ( -z $ONLY || -n ${SELECTED[$app]:-} ) ]]; then
    digest=$(aws ecr describe-images --repository-name "$repo" --image-ids "imageTag=$TAG" \
      --query 'imageDetails[0].imageDigest' --output text 2>/dev/null) \
      || die "$repo has no image tagged $TAG (push it first: Jenkins, or docker push)"
    IMAGE[$app]="${REGISTRY}/${repo}@${digest}"
    echo "new     $app  $TAG  $digest"
  else
    img=$(current_image "$app")
    [[ $img == "${REGISTRY}/${repo}@sha256:"* ]] \
      || die "$app is not running an ECR image yet. Deploy everything once with --tag <sha>"
    IMAGE[$app]=$img
    echo "keep    $app  ${img##*@}"
  fi
done

# Applies manifests, filling in the images and the role and topic ARNs.
apply() {
  local expr=(-e "s#value: \"ALERT_ROLE_ARN\"#value: \"${ALERT_ROLE_ARN}\"#" -e "s#value: \"SNS_TOPIC_ARN\"#value: \"${SNS_TOPIC_ARN}\"#"
              -e "s#value: \"BACKUP_ROLE_ARN\"#value: \"${BACKUP_ROLE_ARN}\"#"
              -e "s#value: \"EXPORT_ROLE_ARN\"#value: \"${EXPORT_ROLE_ARN}\"#")
  for app in "${APPS[@]}"; do expr+=(-e "s#image: citycare-prod/${app}\$#image: ${IMAGE[$app]}#"); done
  for f in "$@"; do sed "${expr[@]}" "$f" | kubectl apply -f -; done
}

# ---------------------------------------------------------------- 4. namespace and storage
step "Namespace and data volumes"
apply 00-namespace.yaml 05-storage.yaml
# A Retained volume whose claim was deleted (destroy.sh) stays "Released" and never binds again
# until the old claim's UID is cleared. The data on the disk is untouched.
for sts in "${STATEFULSETS[@]}"; do
  pv="citycare-prod-${sts}-data"
  if [[ $(kubectl get pv "$pv" -o jsonpath='{.status.phase}') == Released ]]; then
    kubectl patch pv "$pv" --type merge -p '{"spec":{"claimRef":{"uid":null,"resourceVersion":null}}}'
  fi
done

# ---------------------------------------------------------------- 5. secrets
step "Secrets from SSM Parameter Store ($PARAM_PATH)"
names=(mongo-root-password auth-db-password patient-db-password notification-db-password
       mysql-root-password appointment-db-password billing-db-password rabbitmq-password
       jwt-secret internal-api-key mysql-exporter-password mongo-exporter-password backup-db-password
       rabbitmq-auth-password rabbitmq-patient-password rabbitmq-appointment-password
       rabbitmq-billing-password rabbitmq-notification-password extract-db-password)
declare -A S
# GetParameters takes at most 10 names per call, so fetch in batches. A failed call stops here with the
# AWS error, instead of every parameter looking "missing" below.
for ((i = 0; i < ${#names[@]}; i += 10)); do
  batch=("${names[@]:i:10}")
  out=$(aws ssm get-parameters --with-decryption --names "${batch[@]/#/$PARAM_PATH/}" \
          --query 'Parameters[].[Name,Value]' --output text) \
    || die "could not read the SSM parameters under $PARAM_PATH (see the AWS error above)"
  while IFS=$'\t' read -r name value; do
    if [[ -n $name ]]; then S[${name##*/}]=$value; fi
  done <<< "$out"
done
unset out
for n in "${names[@]}"; do
  [[ -n ${S[$n]:-} ]] || die "SSM parameter $PARAM_PATH/$n is missing. Run infra/scripts/prod-secrets.sh"
done

# Reads KEY=value lines on stdin and applies them as Secret <name>. A Secret whose content changed is
# listed in CHANGED_SECRETS: a running pod keeps the old values until it restarts (step 7).
CHANGED_SECRETS=()
put_secret() {
  local out
  out=$(kubectl -n "$NS" create secret generic "$1" --from-env-file=/dev/stdin --dry-run=client -o yaml \
    | kubectl label --local -f - -o yaml app.kubernetes.io/part-of=citycare environment=prod \
    | kubectl apply -f -)
  printf '%s\n' "$out" | sed 's/^/        /'
  if [[ $out == *configured* ]]; then CHANGED_SECRETS+=("$1"); fi
}

printf '%s\n' "MONGO_INITDB_ROOT_USERNAME=root" "MONGO_INITDB_ROOT_PASSWORD=${S[mongo-root-password]}" \
  "AUTH_DB_PASSWORD=${S[auth-db-password]}" "PATIENT_DB_PASSWORD=${S[patient-db-password]}" \
  "NOTIFICATION_DB_PASSWORD=${S[notification-db-password]}" | put_secret mongo-admin
printf '%s\n' "MYSQL_ROOT_PASSWORD=${S[mysql-root-password]}" \
  "APPOINTMENT_DB_PASSWORD=${S[appointment-db-password]}" "BILLING_DB_PASSWORD=${S[billing-db-password]}" \
  | put_secret mysql-admin
printf '%s\n' "RABBITMQ_DEFAULT_USER=hcm" "RABBITMQ_DEFAULT_PASS=${S[rabbitmq-password]}" | put_secret rabbitmq
printf '%s\n' "JWT_SECRET=${S[jwt-secret]}" "INTERNAL_API_KEY=${S[internal-api-key]}" | put_secret app-shared
printf '%s\n' "MYSQL_EXPORTER_PASSWORD=${S[mysql-exporter-password]}" "MONGO_EXPORTER_PASSWORD=${S[mongo-exporter-password]}" \
  | put_secret db-exporters
printf '%s\n' "BACKUP_DB_PASSWORD=${S[backup-db-password]}" | put_secret db-backup
printf '%s\n' "EXTRACT_DB_PASSWORD=${S[extract-db-password]}" | put_secret data-extract

# Kept until the exporters', the backup's and the services' users are set (step 6), then dropped too.
declare -A EXPORTER=([mysql]=${S[mysql-exporter-password]} [mongo]=${S[mongo-exporter-password]})
BACKUP_DB_PASSWORD=${S[backup-db-password]}
EXTRACT_DB_PASSWORD=${S[extract-db-password]}

# ---------------------------------------------------------------- 6. infrastructure
step "Databases, broker and mail sink"
# The databases run as their image's user 999 instead of starting as root (#661120). On volumes made
# before, the old root entrypoints gave every file to 999 already; any file that is not is given to 999
# now, while the old container still runs as root, so the new one can open it. Nothing to do afterwards.
for entry in mysql-0:mysql:/var/lib/mysql mongo-0:mongo:/data/db rabbitmq-0:rabbitmq:/var/lib/rabbitmq; do
  IFS=: read -r pod ctr dir <<<"$entry"
  kubectl -n "$NS" get pod "$pod" >/dev/null 2>&1 || continue
  [[ $(kubectl -n "$NS" exec "$pod" -c "$ctr" -- id -u) == 0 ]] || continue
  n=$(kubectl -n "$NS" exec "$pod" -c "$ctr" -- sh -c "find $dir ! -uid 999 -o ! -gid 999 | wc -l")
  if ((n > 0)); then
    kubectl -n "$NS" exec "$pod" -c "$ctr" -- chown -R 999:999 "$dir"
    echo "$pod: $n files under $dir given to 999"
  fi
done
apply 10-mongo.yaml 11-mysql.yaml 12-rabbitmq.yaml 13-mailhog.yaml
for sts in "${STATEFULSETS[@]}"; do kubectl -n "$NS" rollout status "statefulset/$sts" --timeout=300s; done
kubectl -n "$NS" rollout status deployment/mailhog --timeout=180s

# The database init scripts ran once, when the data volume was new, so the exporters' users are made
# here, on every deploy: created if missing, password and rights reset to match SSM. The new password
# goes in on stdin; the root password is read inside the container from its own environment.
step "Database monitoring users and exporters"
printf '%s\n' \
  "CREATE USER IF NOT EXISTS 'exporter'@'%' IDENTIFIED BY '${EXPORTER[mysql]}' WITH MAX_USER_CONNECTIONS 3;" \
  "ALTER USER 'exporter'@'%' IDENTIFIED BY '${EXPORTER[mysql]}' WITH MAX_USER_CONNECTIONS 3;" \
  "GRANT PROCESS, REPLICATION CLIENT ON *.* TO 'exporter'@'%';" \
  "GRANT SELECT ON performance_schema.* TO 'exporter'@'%';" \
  | kubectl -n "$NS" exec -i mysql-0 -c mysql -- sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot -h127.0.0.1 --protocol=TCP' \
  || die "could not create the MySQL exporter user"
echo "mysql   exporter user ok"
printf '%s\n' \
  "const pwd = '${EXPORTER[mongo]}';" \
  "const admin = connect('mongodb://127.0.0.1:27017/admin');" \
  "admin.auth(process.env.MONGO_INITDB_ROOT_USERNAME, process.env.MONGO_INITDB_ROOT_PASSWORD);" \
  "const roles = [{ role: 'clusterMonitor', db: 'admin' }, { role: 'read', db: 'local' }];" \
  "if (admin.getUser('exporter')) admin.updateUser('exporter', { pwd, roles }); else admin.createUser({ user: 'exporter', pwd, roles });" \
  | kubectl -n "$NS" exec -i mongo-0 -c mongo -- mongosh --quiet --nodb --norc --file /dev/stdin \
  || die "could not create the MongoDB exporter user"
echo "mongo   exporter user ok"
unset EXPORTER
apply 14-db-exporters.yaml

# The backup's read-only users (70-db-backup.yaml), the same way. MySQL: what mysqldump needs for a
# consistent dump of the two app databases, nothing more. MongoDB: the built-in "backup" role.
step "Database backup users and backup CronJob"
printf '%s\n' \
  "CREATE USER IF NOT EXISTS 'backup'@'%' IDENTIFIED BY '${BACKUP_DB_PASSWORD}' WITH MAX_USER_CONNECTIONS 2;" \
  "ALTER USER 'backup'@'%' IDENTIFIED BY '${BACKUP_DB_PASSWORD}' WITH MAX_USER_CONNECTIONS 2;" \
  "GRANT SELECT, SHOW VIEW, TRIGGER, LOCK TABLES, EVENT ON hcm_appointments.* TO 'backup'@'%';" \
  "GRANT SELECT, SHOW VIEW, TRIGGER, LOCK TABLES, EVENT ON hcm_billing.* TO 'backup'@'%';" \
  "GRANT SHOW_ROUTINE ON *.* TO 'backup'@'%';" \
  | kubectl -n "$NS" exec -i mysql-0 -c mysql -- sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot -h127.0.0.1 --protocol=TCP' \
  || die "could not create the MySQL backup user"
echo "mysql   backup user ok"
printf '%s\n' \
  "const pwd = '${BACKUP_DB_PASSWORD}';" \
  "const admin = connect('mongodb://127.0.0.1:27017/admin');" \
  "admin.auth(process.env.MONGO_INITDB_ROOT_USERNAME, process.env.MONGO_INITDB_ROOT_PASSWORD);" \
  "const roles = [{ role: 'backup', db: 'admin' }];" \
  "if (admin.getUser('backup')) admin.updateUser('backup', { pwd, roles }); else admin.createUser({ user: 'backup', pwd, roles });" \
  | kubectl -n "$NS" exec -i mongo-0 -c mongo -- mongosh --quiet --nodb --norc --file /dev/stdin \
  || die "could not create the MongoDB backup user"
echo "mongo   backup user ok"
unset BACKUP_DB_PASSWORD
apply 70-db-backup.yaml

# Least privilege for the services (#661119, Docs/least-privilege.md). The users exist since the init
# scripts; their rights are reset here on every deploy, so PROD volumes made before this change match too.
# MySQL: the statements the services run on their own schema and nothing more. CREATE, INDEX and REFERENCES
# are for the CREATE TABLE IF NOT EXISTS (indexes, foreign keys) each service runs when it starts; no DROP,
# ALTER or GRANT. The GRANT before the REVOKE makes sure there is a grant to revoke.
step "Service users: MySQL grants and RabbitMQ users"
SVC_GRANTS="SELECT, INSERT, UPDATE, DELETE, CREATE, INDEX, REFERENCES"
for pair in appointment_svc:hcm_appointments billing_svc:hcm_billing; do
  printf '%s\n' \
    "GRANT ${SVC_GRANTS} ON ${pair#*:}.* TO '${pair%%:*}'@'%';" \
    "REVOKE ALL PRIVILEGES ON ${pair#*:}.* FROM '${pair%%:*}'@'%';" \
    "GRANT ${SVC_GRANTS} ON ${pair#*:}.* TO '${pair%%:*}'@'%';"
done | kubectl -n "$NS" exec -i mysql-0 -c mysql -- sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot -h127.0.0.1 --protocol=TCP' \
  || die "could not set the MySQL service users' grants"
echo "mysql   appointment_svc, billing_svc: ${SVC_GRANTS}"

# RabbitMQ: one user per service instead of the shared administrator "hcm" (kept for operations only).
# Each may declare, publish to and bind from the hcm.events exchange, and declare, bind and consume only
# the queues named after itself (<service>.<...>). Created or password-reset, rights set, no tags (no
# management UI). The passwords go in on stdin, never on a command line (add_user and change_password
# read it there; with -q they wait forever, so they run without it).
RABBIT_USERS_SH='
set -e
users=$(rabbitmqctl -q list_users </dev/null | awk "NR > 1 { print \$1 }")
while read -r user svc pw; do
  if printf "%s\n" "$users" | grep -qx "$user"; then
    printf "%s\n" "$pw" | rabbitmqctl change_password "$user" >/dev/null
  else
    printf "%s\n" "$pw" | rabbitmqctl add_user "$user" >/dev/null
  fi
  re="^(hcm\\.events|$svc\\..*)\$"
  rabbitmqctl -q set_permissions -p / "$user" "$re" "$re" "$re" </dev/null >/dev/null
  rabbitmqctl -q set_user_tags "$user" </dev/null >/dev/null
  echo "rabbitmq $user: $re"
done'
for svc in auth patient appointment billing notification; do
  printf '%s %s %s\n' "${svc}_svc" "${svc}-service" "${S[rabbitmq-${svc}-password]}"
done | kubectl -n "$NS" exec -i rabbitmq-0 -c rabbitmq -- sh -c "$RABBIT_USERS_SH" \
  || die "could not create the RabbitMQ service users"

# Per-service secrets, written now that the users exist: each service gets only its own database user
# and its own broker user.
mongo_uri() { echo "mongodb://$1:${S[$2]}@mongo:27017/$3?authSource=$3"; }
mysql_uri() { echo "mysql://$1:${S[$2]}@mysql:3306/$3"; }
amqp_uri() { echo "amqp://$1_svc:${S[rabbitmq-$1-password]}@rabbitmq:5672"; }
printf '%s\n' "MONGO_URI=$(mongo_uri auth_svc auth-db-password hcm_auth)" "RABBITMQ_URL=$(amqp_uri auth)" | put_secret auth-service
printf '%s\n' "MONGO_URI=$(mongo_uri patient_svc patient-db-password hcm_patients)" "RABBITMQ_URL=$(amqp_uri patient)" | put_secret patient-service
printf '%s\n' "MONGO_URI=$(mongo_uri notification_svc notification-db-password hcm_notifications)" "RABBITMQ_URL=$(amqp_uri notification)" | put_secret notification-service
printf '%s\n' "MYSQL_URI=$(mysql_uri appointment_svc appointment-db-password hcm_appointments)" "RABBITMQ_URL=$(amqp_uri appointment)" | put_secret appointment-service
printf '%s\n' "MYSQL_URI=$(mysql_uri billing_svc billing-db-password hcm_billing)" "RABBITMQ_URL=$(amqp_uri billing)" | put_secret billing-service
unset S

# ---------------------------------------------------------------- 7. applications
step "Applications, ingress, autoscaling, network policies and health alert"
apply 2*-*.yaml 30-*.yaml 31-*.yaml 40-ingress.yaml 45-hpa.yaml 50-network-policies.yaml 60-health-alert.yaml

# A service whose Secret changed (a new password or broker user) restarts to read it.
for app in "${CHANGED_SECRETS[@]}"; do
  if [[ " ${APPS[*]} " == *" $app "* ]]; then kubectl -n "$NS" rollout restart "deployment/$app"; fi
done

failed=()
for app in "${APPS[@]}"; do
  kubectl -n "$NS" rollout status "deployment/$app" --timeout=300s || failed+=("$app")
done

# The daily extract (72-data-extract.yaml, #661125). After the services, because they create the tables and
# MySQL only accepts column rights on tables that exist.
#   - invoices.updated_at: on tables made before #661125 it is added once. Old rows get the time of their
#     last known change, not today's. billing-service may not ALTER, so it is done here, as root.
#   - user "extract": SELECT on exactly the exported columns. Not on diagnosis, prescription or notes.
if ((${#failed[@]} == 0)); then
  step "Extract user and daily data extract"
  mysql_root() {
    kubectl -n "$NS" exec -i mysql-0 -c mysql -- sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot -h127.0.0.1 --protocol=TCP -N'
  }
  has_column=$(echo "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = 'hcm_billing'
    AND table_name = 'invoices' AND column_name = 'updated_at';" | mysql_root) || die "could not read the invoices table"
  if [[ $has_column == 0 ]]; then
    mysql_root <<'SQL' || die "could not add invoices.updated_at"
ALTER TABLE hcm_billing.invoices
  ADD COLUMN updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP;
UPDATE hcm_billing.invoices SET updated_at = COALESCE(paid_at, created_at);
SQL
    echo "mysql   invoices.updated_at added"
  fi
  mysql_root <<SQL || die "could not create the MySQL extract user"
CREATE USER IF NOT EXISTS 'extract'@'%' IDENTIFIED BY '${EXTRACT_DB_PASSWORD}' WITH MAX_USER_CONNECTIONS 2;
ALTER USER 'extract'@'%' IDENTIFIED BY '${EXTRACT_DB_PASSWORD}' WITH MAX_USER_CONNECTIONS 2;
REVOKE ALL PRIVILEGES, GRANT OPTION FROM 'extract'@'%';
GRANT SELECT (id, doctor_id, patient_user_id, patient_name, patient_email, patient_mrn, appointment_date,
  start_time, end_time, reason, status, cancel_reason, cancelled_by, created_at, updated_at)
  ON hcm_appointments.appointments TO 'extract'@'%';
GRANT SELECT (id, name, specialty) ON hcm_appointments.doctors TO 'extract'@'%';
GRANT SELECT (id, invoice_number, appointment_id, patient_user_id, patient_name, patient_email, doctor_name,
  specialty, service_date, subtotal, tax, total, status, due_date, paid_at, created_at, updated_at)
  ON hcm_billing.invoices TO 'extract'@'%';
SQL
  echo "mysql   extract user ok"
  apply 72-data-extract.yaml
fi
unset EXTRACT_DB_PASSWORD

# ---------------------------------------------------------------- 8. summary
step "Status"
kubectl -n "$NS" get pods -o wide
if ((${#failed[@]})); then
  echo
  echo "Not ready: ${failed[*]}"
  echo "Look at: KUBECONFIG=$PROD_KUBECONFIG kubectl -n $NS describe pod -l app.kubernetes.io/name=${failed[0]}"
  echo "         KUBECONFIG=$PROD_KUBECONFIG kubectl -n $NS logs deploy/${failed[0]}"
  echo "Undo:    KUBECONFIG=$PROD_KUBECONFIG kubectl -n $NS rollout undo deployment/${failed[0]}"
  exit 1
fi
# Remember which commit's manifests run here, and which images, for a rebuild. On the node the files are the
# release's commit (git archive); on a PC they are HEAD, if nothing under k3s/prod was edited.
commit=""
if [[ ${CITYCARE_ON_NODE:-} == 1 ]]; then commit=$TAG
elif git diff --quiet HEAD -- . 2>/dev/null; then commit=$(git rev-parse --short=12 HEAD); fi
kubectl annotate namespace "$NS" --overwrite "citycare/deployed-commit=${commit:-unknown}" >/dev/null || true
prod_save_images
ip=$(prod_public_ip)
cat <<EOF

CityCare PROD is up:  http://$ip   (or http://$ip.sslip.io; the IP changes at every start)
API health:           curl -s http://$ip/api/health
kubectl:              keep a tunnel open with
                        aws ssm start-session --target $INSTANCE_ID --document-name AWS-StartPortForwardingSession --parameters portNumber=6443,localPortNumber=$PROD_K8S_PORT
                      then: KUBECONFIG=$PROD_KUBECONFIG kubectl -n $NS get pods
Monitoring:           k3s/monitoring/deploy.sh prod (once; it is not part of the app deploy)
EOF
