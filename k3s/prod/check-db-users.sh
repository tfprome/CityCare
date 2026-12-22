#!/usr/bin/env bash
# Least-privilege check of the PROD database and broker users (#661119, WBS 4.2.1). Read-only.
#
#   k3s/prod/check-db-users.sh
#
# Checks, against the running PROD cluster:
#   1. users     each service connects with its own user, never root or the broker admin "hcm"
#                (the user names are read from the service Secrets; passwords are never printed)
#   2. mysql     appointment_svc and billing_svc: grants only SELECT, INSERT, UPDATE, DELETE, CREATE, INDEX,
#                REFERENCES on their own schema. Then, logged in as each of them: reading their own schema
#                works; reading the other schema, DROP and ALTER are refused
#   3. mongo     auth_svc, patient_svc, notification_svc: only readWrite on their own database. Logged in as
#                each: counting their own collection works; reading another service's database is refused
#   4. rabbitmq  one user per service, no tags, rights only on the hcm.events exchange and its own queues
#
# The refused probes name a table that does not exist (least_privilege_probe), so even a wrong grant
# changes nothing. The service passwords are read inside the database pods from their own environment.
#
# Report: reports/db-users-<time>.md (copy the table into Docs/least-privilege.md). Exit 1 if a check fails.
# Env: TRAINEE_ID, AWS_REGION, PROD_K8S_PORT, ... (lib/access.sh). Also runs on the node (CITYCARE_ON_NODE=1).
set -euo pipefail
SELF=$(realpath "$0")
cd "$(dirname "$0")"
# shellcheck source=lib/access.sh
source lib/access.sh

NS=citycare-prod
GRANTS_OK="SELECT, INSERT, UPDATE, DELETE, CREATE, REFERENCES, INDEX"

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$SELF"; }
case "${1:-}" in
  "") ;;
  -h | --help) usage; exit 0 ;;
  *) die "unknown argument: $1 (see --help)" ;;
esac

REPORTS=$(cd ../.. && pwd)/reports
mkdir -p "$REPORTS"
ID=$(date +%Y%m%d-%H%M%S)
REPORT="$REPORTS/db-users-$ID.md"
ROWS=()
DETAILS=()
FAILED=0
trap prod_close_tunnel EXIT

# row <area> <check> <expected> <actual>: one table row; FAIL when actual differs from expected
row() {
  local result=PASS
  [[ $3 == "$4" ]] || { result=FAIL; FAILED=$((FAILED + 1)); }
  ROWS+=("| $1 | ${2//|/\\|} | \`${3//|/\\|}\` | \`${4//|/\\|}\` | $result |")
  printf '%-8s %-62s %-9s %-9s %s\n' "$1" "$2" "$3" "$4" "$result"
}

# The pods' own environment holds the passwords: mysql-0 has MYSQL_ROOT_PASSWORD, APPOINTMENT_DB_PASSWORD
# and BILLING_DB_PASSWORD (Secret mysql-admin); mongo-0 the root and the three service passwords (mongo-admin).
mysql_root() {
  kubectl -n "$NS" exec -i mysql-0 -c mysql -- sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot -h127.0.0.1 --protocol=TCP -N'
}
# mysql_as <user> <password env var> <sql>: prints "allowed" or "refused" (and the error in DETAILS)
mysql_as() {
  local out
  if out=$(printf '%s\n' "$3" | kubectl -n "$NS" exec -i mysql-0 -c mysql -- \
      sh -c "MYSQL_PWD=\"\$$2\" exec mysql -u$1 -h127.0.0.1 --protocol=TCP -N" 2>&1); then
    echo allowed
  elif [[ $out == *denied* ]]; then
    DETAILS+=("- \`$1\`: \`$3\` → ${out##*ERROR }")
    echo refused
  else
    DETAILS+=("- \`$1\`: \`$3\` failed for another reason: $out")
    echo error
  fi
}
mongo_js() {
  kubectl -n "$NS" exec -i mongo-0 -c mongo -- mongosh --quiet --nodb --norc --file /dev/stdin
}

# ---------------------------------------------------------------- access
step "PROD access"
prod_resolve
prod_open_tunnel
prod_kubeconfig

# ---------------------------------------------------------------- 1. users
step "1. The user each service connects with (from its Secret)"
# uri_user <secret> <key>: the user name in the URI, never the password
uri_user() {
  kubectl -n "$NS" get secret "$1" -o "jsonpath={.data.$2}" | base64 -d | sed -E 's#^[a-z]+://([^:@/]+).*#\1#'
}
for pair in auth-service:MONGO_URI:auth_svc patient-service:MONGO_URI:patient_svc \
            notification-service:MONGO_URI:notification_svc appointment-service:MYSQL_URI:appointment_svc \
            billing-service:MYSQL_URI:billing_svc; do
  IFS=: read -r svc key user <<<"$pair"
  row users "$svc database user ($key)" "$user" "$(uri_user "$svc" "$key")"
  row users "$svc broker user (RABBITMQ_URL)" "${svc%-service}_svc" "$(uri_user "$svc" RABBITMQ_URL)"
done

# ---------------------------------------------------------------- 2. mysql
step "2. MySQL grants and probes"
for pair in appointment_svc:hcm_appointments:APPOINTMENT_DB_PASSWORD:appointments:hcm_billing.invoices \
            billing_svc:hcm_billing:BILLING_DB_PASSWORD:invoices:hcm_appointments.appointments; do
  IFS=: read -r user db var table other <<<"$pair"
  grants=$(echo "SHOW GRANTS FOR '$user'@'%';" | mysql_root)
  DETAILS+=("- \`SHOW GRANTS FOR $user\`:" "$(printf '%s\n' "$grants" | sed 's/^/    /')")
  own=$(printf '%s\n' "$grants" | grep -F "ON \`$db\`.*" | sed -E 's/^GRANT (.*) ON .*/\1/')
  others=$(printf '%s\n' "$grants" | grep -vF "ON \`$db\`.*" | grep -vc '^GRANT USAGE ON \*\.\* ' || true)
  row mysql "$user grants on $db" "$GRANTS_OK" "${own:-none}"
  row mysql "$user grants elsewhere (besides USAGE)" 0 "$others"
  row mysql "$user: SELECT COUNT(*) FROM $db.$table" allowed "$(mysql_as "$user" "$var" "SELECT COUNT(*) FROM $db.$table;")"
  row mysql "$user: SELECT from $other" refused "$(mysql_as "$user" "$var" "SELECT 1 FROM $other LIMIT 1;")"
  row mysql "$user: DROP TABLE $db.least_privilege_probe" refused "$(mysql_as "$user" "$var" "DROP TABLE $db.least_privilege_probe;")"
  row mysql "$user: ALTER TABLE $db.least_privilege_probe" refused "$(mysql_as "$user" "$var" "ALTER TABLE $db.least_privilege_probe ADD COLUMN x INT;")"
done

# ---------------------------------------------------------------- 3. mongo
step "3. MongoDB roles and probes"
mongo_out=$(mongo_js <<'JS'
const admin = connect('mongodb://127.0.0.1:27017/admin');
admin.auth(process.env.MONGO_INITDB_ROOT_USERNAME, process.env.MONGO_INITDB_ROOT_PASSWORD);
const users = [
  { user: 'auth_svc', db: 'hcm_auth', coll: 'users', env: 'AUTH_DB_PASSWORD', other: 'hcm_patients', otherColl: 'patients' },
  { user: 'patient_svc', db: 'hcm_patients', coll: 'patients', env: 'PATIENT_DB_PASSWORD', other: 'hcm_auth', otherColl: 'users' },
  { user: 'notification_svc', db: 'hcm_notifications', coll: 'notifications', env: 'NOTIFICATION_DB_PASSWORD', other: 'hcm_auth', otherColl: 'users' },
];
const probe = (f) => { try { f(); return 'allowed'; } catch (e) { return e.codeName === 'Unauthorized' ? 'refused' : 'error ' + e.message; } };
for (const u of users) {
  const info = admin.getSiblingDB(u.db).getUser(u.user);
  const roles = info ? info.roles.map((r) => r.role + '@' + r.db).sort().join(',') : 'missing';
  print(['roles', u.user, u.db, roles].join('\t'));
  const conn = connect('mongodb://127.0.0.1:27017/' + u.db);
  conn.auth(u.user, process.env[u.env]);
  print(['probe', u.user, 'count ' + u.db + '.' + u.coll, probe(() => conn.getCollection(u.coll).countDocuments({}))].join('\t'));
  print(['probe', u.user, 'read ' + u.other + '.' + u.otherColl, probe(() => conn.getSiblingDB(u.other).getCollection(u.otherColl).findOne())].join('\t'));
}
JS
) || die "the MongoDB check could not run: $mongo_out"
while IFS=$'\t' read -r kind user a b; do
  case $kind in
    roles) row mongo "$user roles" "readWrite@$a" "$b" ;;
    probe)
      case $a in count*) want=allowed ;; *) want=refused ;; esac
      row mongo "$user: $a" "$want" "$b" ;;
  esac
done <<<"$mongo_out"

# ---------------------------------------------------------------- 4. rabbitmq
step "4. RabbitMQ users and permissions"
rabbit_users=$(kubectl -n "$NS" exec rabbitmq-0 -c rabbitmq -- rabbitmqctl -q list_users </dev/null)
rabbit_perms=$(kubectl -n "$NS" exec rabbitmq-0 -c rabbitmq -- rabbitmqctl -q list_permissions -p / </dev/null)
DETAILS+=("- RabbitMQ users:" "$(sed 's/^/    /' <<<"$rabbit_users")" "- RabbitMQ permissions on vhost /:" "$(sed 's/^/    /' <<<"$rabbit_perms")")
for svc in auth patient appointment billing notification; do
  user=${svc}_svc
  re="^(hcm\\.events|${svc}-service\\..*)\$"
  tags=$(awk -v u="$user" '$1 == u { print $2 }' <<<"$rabbit_users")
  perms=$(awk -v u="$user" '$1 == u { print $2, $3, $4 }' <<<"$rabbit_perms")
  row rabbitmq "$user tags" "[]" "${tags:-missing}"
  row rabbitmq "$user configure, write, read" "$re ×3" \
    "$(if [[ $perms == "$re $re $re" ]]; then echo "$re ×3"; else echo "${perms:-missing}"; fi)"
done

# ---------------------------------------------------------------- report
{
  echo "# Least-privilege check $ID (PROD)"
  echo
  echo "From \`k3s/prod/check-db-users.sh\`. Read-only; the refused probes name a table that does not exist."
  echo
  echo "| Area | Check | Expected | Actual | Result |"
  echo "|---|---|---|---|---|"
  printf '%s\n' "${ROWS[@]}"
  echo
  echo "## Details"
  echo
  printf '%s\n' "${DETAILS[@]}"
} > "$REPORT"

step "Done: $((${#ROWS[@]} - FAILED)) of ${#ROWS[@]} checks passed"
echo "Report: $REPORT"
((FAILED == 0))
