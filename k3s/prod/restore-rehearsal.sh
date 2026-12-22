#!/usr/bin/env bash
# Timed restore rehearsal in PROD (#661116, BR-06.2, BR-06.3): lose a database, restore it, measure.
#
#   k3s/prod/restore-rehearsal.sh [--mysql-db hcm_billing] [--mongo-db hcm_patients] [--yes]
#
# Steps, each with a timestamp in the report:
#   1. BEFORE: /api/health is 200; exact row and document counts of every app database.
#   2. A fresh backup: a Job from CronJob db-backup (the same job as every evening). Its S3 run folder
#      and start time are taken from its log.
#   3. The loss: DROP DATABASE <mysql-db> and dropDatabase(<mongo-db>), as root, inside the database pods.
#   4. Detection: /api/health is watched for 30 s (does the platform notice by itself?).
#   5. The restore: restore.sh --backup <that run> --db <both> --yes (Job, service restart, health).
#   6. AFTER: the counts again. The two restored databases must match BEFORE exactly, and so must the
#      three untouched ones. Any difference fails the rehearsal.
#   7. Report: reports/restore-rehearsal-<time>.md (RTO, RPO, timings, counts). Copy its table into
#      Docs/restore-rehearsal.md.
#
# RTO here = the loss to /api/health 200 with the data back and checked.
# RPO here = the loss time minus the start of the backup used. The rehearsal takes a fresh backup, so this
# is minutes; the RPO by design is one working day (the 18:30 backup), stated next to it.
#
# PROD is unavailable for the restored services during the rehearsal: run it outside pipeline runs and
# tell users first. Writes made between step 2 and step 5 are lost (that is the point).
# Needs what restore.sh needs. Env: TRAINEE_ID, AWS_REGION, PROD_K8S_PORT, ... (lib/access.sh).
set -euo pipefail
SELF=$(realpath "$0")
cd "$(dirname "$0")"
# shellcheck source=lib/access.sh
source lib/access.sh

NS=citycare-prod
MYSQL_DB=hcm_billing
MONGO_DB=hcm_patients
YES=""
MYSQL_ALL=(hcm_appointments hcm_billing)
MONGO_ALL=(hcm_auth hcm_patients hcm_notifications)

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,24p' "$SELF"; }
now() { date +%s; }
iso() { date -d "@$1" -Is; }

while (($#)); do
  case "$1" in
    --mysql-db) MYSQL_DB=${2:-}; shift 2 ;;
    --mongo-db) MONGO_DB=${2:-}; shift 2 ;;
    --yes) YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done
[[ " ${MYSQL_ALL[*]} " == *" $MYSQL_DB "* ]] || die "--mysql-db must be one of: ${MYSQL_ALL[*]}"
[[ " ${MONGO_ALL[*]} " == *" $MONGO_DB "* ]] || die "--mongo-db must be one of: ${MONGO_ALL[*]}"

REPORTS=$(cd ../.. && pwd)/reports
mkdir -p "$REPORTS"
ID=$(date +%Y%m%d-%H%M%S)
REPORT="$REPORTS/restore-rehearsal-$ID.md"
WORK=$(mktemp -d)
trap 'prod_close_tunnel; rm -rf "$WORK"' EXIT

# Exact counts, one line each: "<engine> <db>.<table or collection> <count>". Root credentials are read
# inside the pods from their own environment.
mysql_counts() {
  local sql
  sql=$(kubectl -n "$NS" exec -i mysql-0 -c mysql -- sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot -h127.0.0.1 -N' <<'SQL' | paste -sd'|' | sed 's/|/ UNION ALL /g'
SELECT CONCAT('SELECT ', CHAR(39), table_schema, '.', table_name, CHAR(39), ', COUNT(*) FROM ',
              CHAR(96), table_schema, CHAR(96), '.', CHAR(96), table_name, CHAR(96))
FROM information_schema.tables
WHERE table_schema IN ('hcm_appointments', 'hcm_billing') AND table_type = 'BASE TABLE'
ORDER BY table_schema, table_name;
SQL
)
  [[ -n $sql ]] || return 0
  kubectl -n "$NS" exec -i mysql-0 -c mysql -- sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot -h127.0.0.1 -N' <<<"$sql;" \
    | awk '{ print "mysql", $1, $2 }'
}
mongo_counts() {
  kubectl -n "$NS" exec -i mongo-0 -c mongo -- mongosh --quiet --nodb --norc --file /dev/stdin <<'JS'
const admin = connect('mongodb://127.0.0.1:27017/admin');
admin.auth(process.env.MONGO_INITDB_ROOT_USERNAME, process.env.MONGO_INITDB_ROOT_PASSWORD);
for (const name of ['hcm_auth', 'hcm_patients', 'hcm_notifications']) {
  const d = admin.getSiblingDB(name);
  for (const c of d.getCollectionNames().sort()) print('mongo ' + name + '.' + c + ' ' + d.getCollection(c).countDocuments({}));
}
JS
}
counts() { { mysql_counts; mongo_counts; } | sort; }
health() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://$IP/api/health" || true; }

# ---------------------------------------------------------------- 0. access and confirmation
step "PROD access"
prod_resolve
prod_open_tunnel
prod_kubeconfig
IP=$(prod_public_ip)
echo "public IP $IP"
if [[ -z $YES ]]; then
  echo
  echo "This DROPS $MYSQL_DB (MySQL) and $MONGO_DB (MongoDB) in PROD and restores them from a fresh backup."
  read -r -p 'Type "rehearse" to go on: ' answer
  [[ $answer == rehearse ]] || die "cancelled"
fi

# ---------------------------------------------------------------- 1. before
step "1. BEFORE"
[[ $(health) == 200 ]] || die "/api/health is not 200 before the rehearsal: fix PROD first"
counts > "$WORK/before.txt"
[[ -s $WORK/before.txt ]] || die "could not read any counts"
grep -E " ($MYSQL_DB|$MONGO_DB)\." "$WORK/before.txt" | sed 's/^/    /'

# ---------------------------------------------------------------- 2. fresh backup
step "2. Fresh backup"
bjob="db-backup-rehearsal-$ID"
kubectl -n "$NS" create job --from=cronjob/db-backup "$bjob"
t=$(now)
while :; do
  ok=0 failed=0
  read -r ok failed < <(kubectl -n "$NS" get job "$bjob" -o jsonpath='{.status.succeeded} {.status.failed}{"\n"}' 2>/dev/null) || true
  [[ ${ok:-0} -ge 1 ]] && break
  [[ ${failed:-0} -ge 1 ]] && die "the backup Job failed: kubectl -n $NS logs job/$bjob --all-containers"
  (( $(now) - t < 900 )) || die "the backup Job did not finish in 15 minutes"
  sleep 5
done
kubectl -n "$NS" logs "job/$bjob" -c upload > "$WORK/backup.log"
RUN=$(sed -n 's#.*uploaded to s3://[^/]*/db/\([0-9-]*/[0-9]*\)/.*#\1#p' "$WORK/backup.log" | tail -n 1)
B_START=$(sed -n 's/^started: *//p' "$WORK/backup.log" | head -n 1)
[[ -n $RUN && -n $B_START ]] || die "could not read the run folder from the backup log"
T_BACKUP=$(date -d "$B_START" +%s)
echo "backup run $RUN, started $B_START"

# ---------------------------------------------------------------- 3. the loss
step "3. The loss"
T_LOSS=$(now)
kubectl -n "$NS" exec mysql-0 -c mysql -- sh -c "MYSQL_PWD=\"\$MYSQL_ROOT_PASSWORD\" mysql -uroot -h127.0.0.1 -e 'DROP DATABASE \`$MYSQL_DB\`'"
kubectl -n "$NS" exec -i mongo-0 -c mongo -- mongosh --quiet --nodb --norc --file /dev/stdin <<JS
const admin = connect('mongodb://127.0.0.1:27017/admin');
admin.auth(process.env.MONGO_INITDB_ROOT_USERNAME, process.env.MONGO_INITDB_ROOT_PASSWORD);
admin.getSiblingDB('$MONGO_DB').dropDatabase();
JS
echo "dropped $MYSQL_DB and $MONGO_DB at $(iso "$T_LOSS")"

# ---------------------------------------------------------------- 4. detection
step "4. Detection (/api/health for 30 s)"
T_DETECT="" DETECT_CODE=""
for _ in $(seq 1 10); do
  c=$(health)
  if [[ $c != 200 ]]; then T_DETECT=$(now); DETECT_CODE=$c; break; fi
  sleep 3
done
if [[ -n $T_DETECT ]]; then
  DETECTION="/api/health answered $DETECT_CODE after $((T_DETECT - T_LOSS)) s"
else
  DETECTION="not detected by /api/health within 30 s (it still answered 200)"
fi
echo "$DETECTION"

# ---------------------------------------------------------------- 5. restore
step "5. Restore"
T_RESTORE=$(now)
./restore.sh --backup "$RUN" --db "$MYSQL_DB,$MONGO_DB" --yes 2>&1 | tee "$WORK/restore.log"
T_HEALTHY=$(now)
JOB_S=$(sed -n 's/^restore job: *\([0-9]*\) s$/\1/p' "$WORK/restore.log" | tail -n 1)

# ---------------------------------------------------------------- 6. after
step "6. AFTER: counts"
counts > "$WORK/after.txt"
T_VERIFIED=$(now)
if diff -u "$WORK/before.txt" "$WORK/after.txt" > "$WORK/diff.txt"; then
  VERDICT="PASS: every table and collection has the same count as before the loss"
else
  VERDICT="FAIL: counts differ (see the diff in the report)"
fi
echo "$VERDICT"

# ---------------------------------------------------------------- 7. report
RTO=$((T_VERIFIED - T_LOSS))
RPO=$((T_LOSS - T_BACKUP))
{
  echo "# Restore rehearsal $ID (PROD)"
  echo
  echo "| | |"
  echo "|---|---|"
  echo "| Databases lost | \`$MYSQL_DB\` (MySQL), \`$MONGO_DB\` (MongoDB) |"
  echo "| Backup used | \`s3://${PREFIX}-s3-backup1/db/$RUN/\`, started $B_START (Job \`$bjob\`) |"
  echo "| Loss | $(iso "$T_LOSS") |"
  echo "| Detection | $DETECTION |"
  echo "| Restore started | $(iso "$T_RESTORE") ($((T_RESTORE - T_LOSS)) s after the loss) |"
  echo "| Restore Job | ${JOB_S:-?} s (download, checksums, drop and restore) |"
  echo "| Healthy | $(iso "$T_HEALTHY") (services restarted, /api/health 200) |"
  echo "| Verified | $(iso "$T_VERIFIED") (counts compared) |"
  echo "| **RTO measured** | **$RTO s** (loss to verified) |"
  echo "| **RPO measured** | **$RPO s** (backup start to loss; fresh backup) |"
  echo "| RPO by design | one working day: the 18:30 backup on working days (BR-06.3: ≤ 24 h) |"
  echo "| Result | $VERDICT |"
  echo
  echo "## Counts of the restored databases"
  echo
  echo "| Table / collection | Before | After |"
  echo "|---|---|---|"
  join -a1 -a2 -e '-' -o '0,1.2,2.2' <(grep -E "^(mysql|mongo) ($MYSQL_DB|$MONGO_DB)\." "$WORK/before.txt" | awk '{ print $2, $3 }' | sort) \
                                     <(grep -E "^(mysql|mongo) ($MYSQL_DB|$MONGO_DB)\." "$WORK/after.txt" | awk '{ print $2, $3 }' | sort) \
    | awk '{ printf "| `%s` | %s | %s |\n", $1, $2, $3 }'
  if [[ -s $WORK/diff.txt ]]; then
    echo
    echo "## Differences"
    echo
    echo '```diff'
    cat "$WORK/diff.txt"
    echo '```'
  fi
  echo
  echo "## Restore log"
  echo
  echo '```'
  cat "$WORK/restore.log"
  echo '```'
} > "$REPORT"

step "Done"
echo "RTO $RTO s, RPO $RPO s. $VERDICT"
echo "Report: $REPORT"
[[ $VERDICT == PASS* ]]
