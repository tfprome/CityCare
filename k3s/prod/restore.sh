#!/usr/bin/env bash
# Restore CityCare PROD databases from a backup in S3 (#661116, BR-06.2). Run it from your PC.
#
#   k3s/prod/restore.sh --list                          list the backup runs in S3, newest last
#   k3s/prod/restore.sh [--backup <run>|latest] [--db <a,b>] [--yes]
#     --backup <run>   a run folder, YYYY-MM-DD/HHMMSS, as --list prints it (default: latest)
#     --db <a,b>       databases to restore (default: all five)
#                      MySQL: hcm_appointments hcm_billing   MongoDB: hcm_auth hcm_patients hcm_notifications
#     --yes            do not ask; for restore-rehearsal.sh
#
# What it does:
#   1. Checks the run has SHA256SUMS and the files for the chosen databases.
#   2. Asks you to type "restore": every chosen database is REPLACED by the backup. Rows written after
#      the backup are lost.
#   3. Applies 71-db-restore.yaml as Job db-restore-<time>: download and checksum check, then per database
#      drop and restore (MySQL, then MongoDB). Waits for it and prints its log.
#   4. Restarts the services of those databases (their pooled connections pointed at the dropped
#      database), waits until they are Ready, and checks /api/health on the public IP.
#   5. Prints the timings: "restore job" and "total" (start to healthy).
#
# Reaches the cluster like deploy.sh: SSM tunnel and kubeconfig from S3 (lib/access.sh). An open tunnel
# is reused. Needs: aws (v2) + session-manager-plugin, kubectl, curl.
# Env: RESTORE_TIMEOUT (seconds for the Job, default 900), plus the overrides of lib/access.sh.
set -euo pipefail
SELF=$(realpath "$0")
cd "$(dirname "$0")"
# shellcheck source=lib/access.sh
source lib/access.sh

NS=citycare-prod
BUCKET="${PREFIX}-s3-backup1"
RESTORE_TIMEOUT=${RESTORE_TIMEOUT:-900}
MYSQL_ALL=(hcm_appointments hcm_billing)
MONGO_ALL=(hcm_auth hcm_patients hcm_notifications)
declare -A SERVICE=([hcm_appointments]=appointment-service [hcm_billing]=billing-service
                    [hcm_auth]=auth-service [hcm_patients]=patient-service [hcm_notifications]=notification-service)

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,22p' "$SELF"; }
now() { date +%s; }

# Complete runs only (those with SHA256SUMS, written last by the backup Job), oldest first.
list_runs() {
  local keys
  keys=$(aws s3api list-objects-v2 --bucket "$BUCKET" --prefix db/ --query 'Contents[].Key' --output text) || return 1
  tr '\t' '\n' <<<"$keys" | sed -n 's#^db/\([0-9-]*/[0-9]*\)/SHA256SUMS$#\1#p' | sort
}

RUN=latest DBS="" YES="" LIST=""
while (($#)); do
  case "$1" in
    --list) LIST=1; shift ;;
    --backup) RUN=${2:-}; shift 2 ;;
    --db) DBS=${2:-}; shift 2 ;;
    --yes) YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

if [[ -n $LIST ]]; then
  runs=$(list_runs) || die "could not list s3://$BUCKET/db/"
  [[ -n $runs ]] || { echo "no backups in s3://$BUCKET/db/"; exit 0; }
  echo "$runs"
  exit 0
fi

# ---------------------------------------------------------------- what to restore
MYSQL_DBS=() MONGO_DBS=()
if [[ -z $DBS ]]; then
  MYSQL_DBS=("${MYSQL_ALL[@]}"); MONGO_DBS=("${MONGO_ALL[@]}")
else
  IFS=, read -r -a wanted <<<"$DBS"
  for db in "${wanted[@]}"; do
    if [[ " ${MYSQL_ALL[*]} " == *" $db "* ]]; then MYSQL_DBS+=("$db")
    elif [[ " ${MONGO_ALL[*]} " == *" $db "* ]]; then MONGO_DBS+=("$db")
    else die "--db: '$db' is not one of: ${MYSQL_ALL[*]} ${MONGO_ALL[*]}"
    fi
  done
fi
ALL_DBS=("${MYSQL_DBS[@]}" "${MONGO_DBS[@]}")
((${#ALL_DBS[@]})) || die "no database chosen"

[[ $RUN == latest || $RUN =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}/[0-9]{6}$ ]] \
  || die "--backup must be latest or look like 2026-12-22/183004, got '$RUN'"

step "Backup run"
prod_resolve
if [[ $RUN == latest ]]; then
  RUN=$(list_runs | tail -n 1)
  [[ -n $RUN ]] || die "no backups in s3://$BUCKET/db/ (run one: kubectl -n $NS create job --from=cronjob/db-backup ...)"
fi
files=$(aws s3 ls "s3://$BUCKET/db/$RUN/" | awk '{ print $4 }') \
  || die "s3://$BUCKET/db/$RUN/ does not exist or cannot be read (see --list)"
grep -qx SHA256SUMS <<<"$files" || die "s3://$BUCKET/db/$RUN/ has no SHA256SUMS: not a complete backup (see --list)"
if ((${#MYSQL_DBS[@]})); then grep -qx mysql.sql.gz <<<"$files" || die "this run has no mysql.sql.gz"; fi
for db in "${MONGO_DBS[@]}"; do grep -qx "mongo-$db.archive.gz" <<<"$files" || die "this run has no mongo-$db.archive.gz"; done
echo "run:        s3://$BUCKET/db/$RUN/"
echo "databases:  ${ALL_DBS[*]}"
echo "services:   $(for db in "${ALL_DBS[@]}"; do printf '%s ' "${SERVICE[$db]}"; done)"

if [[ -z $YES ]]; then
  echo
  echo "Every database above is REPLACED by the backup of $RUN. Rows written since then are lost."
  read -r -p 'Type "restore" to go on: ' answer
  [[ $answer == restore ]] || die "cancelled"
fi

# ---------------------------------------------------------------- cluster access
step "Cluster access"
trap prod_close_tunnel EXIT
prod_open_tunnel
prod_kubeconfig
kubectl -n "$NS" get secret mysql-admin mongo-admin >/dev/null || die "the mysql-admin / mongo-admin Secrets are missing (run deploy.sh)"

# ---------------------------------------------------------------- the restore Job
T0=$(now)
id=$(date +%Y%m%d-%H%M%S)
job="db-restore-$id"
step "Restore Job $job (started $(date -Is))"
sed -e "s#db-restore-RESTORE_ID#$job#" \
    -e "s#value: \"BACKUP_RUN\"#value: \"$RUN\"#" \
    -e "s#value: \"BACKUP_ROLE_ARN\"#value: \"$BACKUP_ROLE_ARN\"#" \
    -e "s#value: \"MYSQL_DATABASES\"#value: \"${MYSQL_DBS[*]}\"#" \
    -e "s#value: \"MONGO_DATABASES\"#value: \"${MONGO_DBS[*]}\"#" \
    71-db-restore.yaml | kubectl apply -f -

result=""
while (( $(now) - T0 < RESTORE_TIMEOUT )); do
  ok=0 failed=0
  read -r ok failed < <(kubectl -n "$NS" get job "$job" -o jsonpath='{.status.succeeded} {.status.failed}{"\n"}' 2>/dev/null) || true
  if [[ ${ok:-0} -ge 1 ]]; then result=ok; break; fi
  if [[ ${failed:-0} -ge 1 ]]; then result=failed; break; fi
  sleep 5
done
T_JOB=$(now)
echo "--- Job log"
kubectl -n "$NS" logs "job/$job" --all-containers --prefix 2>&1 | sed 's/^/    /' || true
[[ $result == ok ]] || die "the restore Job ${result:-timed out after ${RESTORE_TIMEOUT}s}. Look at: kubectl -n $NS describe job/$job"
echo "restore job: $((T_JOB - T0)) s"

# ---------------------------------------------------------------- services
step "Restarting the services of the restored databases"
svcs=()
for db in "${ALL_DBS[@]}"; do svcs+=("deployment/${SERVICE[$db]}"); done
kubectl -n "$NS" rollout restart "${svcs[@]}"
for s in "${svcs[@]}"; do kubectl -n "$NS" rollout status "$s" --timeout=300s; done

step "Health"
ip=$(prod_public_ip)
code=000
for _ in $(seq 1 24); do
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://$ip/api/health" || true)
  [[ $code == 200 ]] && break
  sleep 5
done
T_END=$(now)
[[ $code == 200 ]] || die "/api/health on http://$ip answered $code after the restore"
echo "/api/health: 200"

step "Done"
cat <<EOF
restored:     ${ALL_DBS[*]}
from:         s3://$BUCKET/db/$RUN/
job:          $job
restore job:  $((T_JOB - T0)) s
total:        $((T_END - T0)) s   (Job start to /api/health 200)
EOF
