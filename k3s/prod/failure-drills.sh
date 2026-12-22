#!/usr/bin/env bash
# Failure drills in PROD (#661117, WBS 4.1.3, BR-06.4): break one thing on purpose, time the recovery.
#
#   k3s/prod/failure-drills.sh <drill>... [options]
#
# Drills, run in the order given, each from a healthy start (all Ready, /api/health 200):
#   pod        deletes one pod of a service (--app, default appointment-service). Its Deployment replaces it.
#   rabbitmq   deletes rabbitmq-0. The StatefulSet replaces it; the services must reconnect on their own.
#   node       drains the node, reboots the EC2 instance, uncordons the node.
#              --no-drain: hard reboot, not drained first (an unplanned restart).
#              --no-reboot: drain and uncordon only.
#   stopstart  stops the instance and starts it again, like the daily schedule (the public IP changes).
#   daily      no fault: times the last start (the 09:00 schedule) from EC2 LaunchTime to every pod Ready.
#   all        pod, rabbitmq and node.
#
# Options: --app <deployment>   the service for the pod drill
#          --grace <s>          pod and rabbitmq: kubectl delete --grace-period (default: the pod's own)
#          --no-drain, --no-reboot   (node drill)
#          --yes                no confirmation
#
# Measured for each drill, in seconds from the fault:
#   detected   first /api/health answer that is not 200 (a prober asks every second, through Traefik,
#              the same path a user takes)
#   back       the new pod Ready (pod, rabbitmq), or the node Ready after its reboot (node, stopstart)
#   recovered  every Deployment and StatefulSet in citycare-prod Ready, then 3 /api/health 200 in a row
#   down       how long /api/health was not 200, and how many prober requests failed
#   data loss  exact row and document counts of the 5 app databases, before and after: a count that
#              went down, or a table that is gone, is a loss and fails the drill. rabbitmq also counts
#              the events the Node.js services could not publish ("cannot publish" in their logs).
# Also the pods restarted by the fault. For rabbitmq: the 4 consumer queues before and after (they are
# durable and must still exist, each with a consumer again).
#
# Report: reports/failure-drills-<time>.md. Copy its table rows into Docs/failure-drills.md.
#
# Run on a weekday before 18:30 (the backup) and outside pipeline runs. Part of PROD is down in each
# drill. node and stopstart run from the engineer PC only: they reopen the SSM tunnel themselves, so
# close any tunnel you opened on PROD_K8S_PORT first. The EC2 rights they need (reboot, stop, start) are
# checked with --dry-run before anything is broken.
# Env: TRAINEE_ID, AWS_REGION, PROD_K8S_PORT, ... (lib/access.sh).
set -euo pipefail
SELF=$(realpath "$0")
cd "$(dirname "$0")"
# shellcheck source=lib/access.sh
source lib/access.sh

NS=citycare-prod
APP=appointment-service
GRACE=""
DRAIN=1
REBOOT=1
YES=""
DRILLS=()
QUEUES=(notification-service.events appointment-service.users billing-service.appointments patient-service.users)
TIMEOUT=900 # seconds, for each wait on the way back

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$SELF"; }
now_ms() { date +%s%3N; }
hms() { date -d "@$(($1 / 1000))" '+%H:%M:%S'; }
# s <from ms> <to ms>: whole seconds between them
s() { echo $((($2 - $1 + 500) / 1000)); }

while (($#)); do
  case "$1" in
    pod | rabbitmq | node | stopstart | daily) DRILLS+=("$1"); shift ;;
    all) DRILLS+=(pod rabbitmq node); shift ;;
    --app) APP=${2:-}; shift 2 ;;
    --grace) GRACE=${2:-}; shift 2 ;;
    --no-drain) DRAIN=""; shift ;;
    --no-reboot) REBOOT=""; shift ;;
    --yes) YES=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
((${#DRILLS[@]})) || { usage; exit 1; }
[[ -z $GRACE || $GRACE =~ ^[0-9]+$ ]] || die "--grace needs a number of seconds"
[[ -n $DRAIN || -n $REBOOT ]] || die "--no-drain with --no-reboot leaves nothing to drill"
needs_pc=""
for d in "${DRILLS[@]}"; do [[ $d == node || $d == stopstart ]] && needs_pc=1; done
if [[ -n $needs_pc ]] && _prod_on_node; then
  die "the node and stopstart drills restart the node they would run on: run them from the engineer PC"
fi

REPORTS=$(cd ../.. && pwd)/reports
mkdir -p "$REPORTS"
ID=$(date +%Y%m%d-%H%M%S)
REPORT="$REPORTS/failure-drills-$ID.md"
WORK=$(mktemp -d)
PROBE=""
PROBE_PID=""
NODE=""
CORDONED=""
STOPPED=""
FAILED=""

cleanup() {
  probe_stop
  if [[ -n $CORDONED ]]; then
    kubectl uncordon "$NODE" >/dev/null 2>&1 \
      || printf 'WARNING: the node may still be cordoned: kubectl uncordon %s\n' "$NODE" >&2
  fi
  if [[ -n $STOPPED ]]; then
    printf 'WARNING: PROD was stopped by this drill and not started again:\n  aws ec2 start-instances --instance-ids %s\n' "$INSTANCE_ID" >&2
  fi
  if [[ -z ${REPORTED:-} && -s ${ROWS:-/nonexistent} ]]; then
    write_report "Stopped early: the drills after the last row did not run (see the console for the error)."
    printf 'Report (stopped early, the drills that ran): %s\n' "$REPORT" >&2
  fi
  prod_close_tunnel
  rm -rf "$WORK"
}
trap cleanup EXIT

# ---------------------------------------------------------------- prober
# Appends "<ms> <HTTP code>" to $PROBE about every second; 000 means no answer within 2 s.
probe_start() {
  probe_stop
  (
    while :; do
      t=$(date +%s%3N)
      c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://$1/api/health" 2>/dev/null) || true
      echo "$t ${c:-000}"
      sleep 1
    done
  ) >> "$PROBE" &
  PROBE_PID=$!
}
probe_stop() {
  if [[ -n $PROBE_PID ]]; then
    kill "$PROBE_PID" 2>/dev/null || true
    wait "$PROBE_PID" 2>/dev/null || true
    PROBE_PID=""
  fi
}
# probe_stats <from ms> <to ms>: "<first failure ms or -> <last failure ms or -> <failed> <total>"
probe_stats() {
  awk -v a="$1" -v b="$2" '$1 >= a && $1 <= b { n++; if ($2 != "200") { bad++; if (f == "") f = $1; l = $1 } }
    END { printf "%s %s %d %d\n", (f == "" ? "-" : f), (l == "" ? "-" : l), bad, n }' "$PROBE"
}
# healthy_after <ms>: the time of the first of 3 answers 200 in a row, all at or after <ms>
healthy_after() {
  awk -v a="$1" '$1 >= a { if ($2 == "200") { if (!run) t = $1; if (++run == 3) { print t; exit } } else run = 0 }' "$PROBE"
}
healthy_since() { [[ -n $(healthy_after "$1") ]]; }
health() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://$IP/api/health" || true; }

# ---------------------------------------------------------------- cluster checks
# wait_for <timeout s> <command...>: runs the command every 2 s until it succeeds; 1 on timeout.
wait_for() {
  local end=$(($(date +%s) + $1))
  shift
  until "$@"; do
    (($(date +%s) < end)) || return 1
    sleep 2
  done
}
# Every Deployment and StatefulSet has all its replicas Ready.
all_ready() {
  kubectl -n "$NS" get deploy,statefulset --request-timeout=10s \
    -o jsonpath='{range .items[*]}{.metadata.name}|{.spec.replicas}|{.status.readyReplicas}{"\n"}{end}' 2>/dev/null \
    | awk -F'|' '{ n++; if ($2 != $3) bad = 1 } END { exit (n == 0 || bad) }'
}
pod_uids() { kubectl -n "$NS" get pods -l "$1" -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}'; }
# new_pod_ready <label selector> <file of old UIDs>: a pod that was not there before is Ready.
new_pod_ready() {
  kubectl -n "$NS" get pods -l "$1" --request-timeout=10s \
    -o jsonpath='{range .items[*]}{.metadata.uid} {.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null \
    | awk -v f="$2" 'BEGIN { while ((getline u < f) > 0) old[u] = 1 } $2 == "True" && !($1 in old) { ok = 1 } END { exit !ok }'
}
# "<pod> <restarts of all its containers>", sorted; finished Job pods left out.
restarts() {
  kubectl -n "$NS" get pods --field-selector=status.phase!=Succeeded --request-timeout=10s \
    -o jsonpath='{range .items[*]}{.metadata.name} {range .status.containerStatuses[*]}{.restartCount} {end}{"\n"}{end}' \
    | awk '{ n = 0; for (i = 2; i <= NF; i++) n += $i; print $1, n }' | sort
}
# restart_changes <before> <after>: markdown list of pods restarted, replaced or new.
restart_changes() {
  join -a1 -a2 -e '-' -o '0,1.2,2.2' "$1" "$2" | awk '
    $2 == "-" { print "- `" $1 "`: new pod (restarts " $3 ")"; c++; next }
    $3 == "-" { print "- `" $1 "`: deleted"; c++; next }
    $3 < $2   { print "- `" $1 "`: replaced (new pod, same name)"; c++; next }
    $3 > $2   { print "- `" $1 "`: restarted " ($3 - $2) " time(s)"; c++ }
    END { if (!c) print "- none" }'
}
restarted_count() { join -o '1.2,2.2' "$1" "$2" | awk '$2 > $1 { n++ } END { print n + 0 }'; }
queues() {
  kubectl -n "$NS" exec rabbitmq-0 -c rabbitmq -- rabbitmqctl list_queues --quiet --no-table-headers name messages consumers 2>/dev/null \
    | awk 'NF == 3 { print $1, $2, $3 }' | sort
}
queues_consumed() {
  local q name
  q=$(queues) || return 1
  for name in "${QUEUES[@]}"; do
    awk -v n="$name" '$1 == n && $3 >= 1 { ok = 1 } END { exit !ok }' <<<"$q" || return 1
  done
}

# ---------------------------------------------------------------- data loss
# Exact counts, one line each: "<engine> <db>.<table or collection> <count>" (as in restore-rehearsal.sh).
# Root credentials are read inside the pods from their own environment.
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
db_counts() { { mysql_counts; mongo_counts; } | sort; }
# data_loss <before> <after>: sets DATA (the table cell) and returns 1 when a count went down or a
# table or collection is gone. New rows (a user writing during the drill) are not a loss.
data_loss() {
  local n lost
  n=$(wc -l < "$1")
  if ((n == 0)); then DATA="not measured (no counts before)"; return 0; fi
  lost=$(join -a1 -e 0 -o '0,1.2,2.2' <(awk '{ print $2, $3 }' "$1" | sort) <(awk '{ print $2, $3 }' "$2" | sort) \
    | awk '$3 < $2 { printf "%s`%s` %d → %d", (c++ ? ", " : ""), $1, $2, $3 }')
  if [[ -z $lost ]]; then
    DATA="none ($n tables and collections, no count lower)"
  else
    DATA="**LOST: $lost**"
    return 1
  fi
}
# dropped_events <since s> <restarts before> <restarts after>: events the 4 Node.js services could not
# publish ("cannot publish … not connected"), in their logs of the drill window. The logs of a container
# that restarted during the drill are read with --previous.
NODE_APPS=(auth-service patient-service appointment-service billing-service)
dropped_events() {
  local pod app restarted
  restarted=$(join -o '0,1.2,2.2' "$2" "$3" | awk '$3 > $2 { print $1 }')
  for app in "${NODE_APPS[@]}"; do
    for pod in $(kubectl -n "$NS" get pods -l "app.kubernetes.io/name=$app" -o jsonpath='{.items[*].metadata.name}'); do
      kubectl -n "$NS" logs "$pod" --since="${1}s" 2>/dev/null || true
      if grep -qx "$pod" <<<"$restarted"; then kubectl -n "$NS" logs "$pod" --previous 2>/dev/null || true; fi
    done
  done | grep -c 'cannot publish' || true
}

# The API through the tunnel. After a reboot or a start the old SSM session is dead: open a new one,
# without dying while the node is still booting. A tunnel whose API keeps failing is replaced.
API_FAILS=0
api_up() {
  local i
  if ! _prod_port_open; then
    prod_close_tunnel
    aws ssm start-session --target "$INSTANCE_ID" --document-name AWS-StartPortForwardingSession \
      --parameters "portNumber=6443,localPortNumber=$PROD_K8S_PORT" </dev/null >/dev/null 2>&1 &
    PROD_TUNNEL_PID=$!
    for i in $(seq 1 20); do _prod_port_open && break; sleep 1; done
    _prod_port_open || { prod_close_tunnel; return 1; }
  fi
  if kubectl get --raw /readyz --request-timeout=5s >/dev/null 2>&1; then
    API_FAILS=0
    return 0
  fi
  API_FAILS=$((API_FAILS + 1))
  if ((API_FAILS >= 6)); then prod_close_tunnel; API_FAILS=0; fi
  return 1
}
# node_back <boot ID before>: the node booted again (new boot ID) and is Ready.
node_back() {
  local boot ready
  api_up || return 1
  boot=$(kubectl get node "$NODE" -o jsonpath='{.status.nodeInfo.bootID}' --request-timeout=5s 2>/dev/null) || return 1
  ready=$(kubectl get node "$NODE" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' --request-timeout=5s 2>/dev/null) || return 1
  [[ -n $boot && $boot != "$1" && $ready == True ]]
}
boot_id() { kubectl get node "$NODE" -o jsonpath='{.status.nodeInfo.bootID}'; }
ec2_allowed() {
  local out
  out=$(aws ec2 "$1" --dry-run --instance-ids "$INSTANCE_ID" 2>&1) || true
  [[ $out == *DryRunOperation* ]] || die "the AWS user may not call ec2 $1 on $INSTANCE_ID: ${out:0:300}"
}

baseline() {
  wait_for 180 all_ready || die "PROD is not all Ready before the $1 drill: kubectl -n $NS get pods"
  [[ $(health) == 200 ]] || die "/api/health is not 200 before the $1 drill: fix PROD first"
}

# recover: every workload Ready, then 3 x 200. Sets T_READY and T_REC; 1 on timeout.
recover() {
  T_READY="" T_REC=""
  wait_for "$TIMEOUT" all_ready || return 1
  T_READY=$(now_ms)
  wait_for 120 healthy_since "$T_READY" || return 1
  T_REC=$(healthy_after "$T_READY")
}

# ---------------------------------------------------------------- report helpers
ROWS=$WORK/rows.md
DETAILS=$WORK/details.md
: > "$ROWS"
: > "$DETAILS"
# write_report: the report, from the rows so far. Also called on exit if the script stops early (a
# drill that did not recover leaves PROD unready, so the next drill cannot start), so the drills that
# ran are kept.
REPORTED=""
write_report() {
  {
    echo "# Failure drills $ID (PROD)"
    echo
    echo "Times in seconds from the fault (stopstart and daily: from the start). Recovered = every Deployment and"
    echo "StatefulSet Ready and 3 \`/api/health\` 200 in a row. Down = how long \`/api/health\` was not 200 for the"
    echo "prober (one request a second through Traefik), and its failed requests. Data loss = exact row and"
    echo "document counts of the 5 app databases before and after: a count that went down is a loss. For"
    echo "rabbitmq also the events the services could not publish while it was down (from their logs)."
    echo
    [[ -z ${1:-} ]] || { echo "**$1**"; echo; }
    echo "| Date | Drill | Fault | Detected | Back | Recovered | Down | Data loss | Result | Notes |"
    echo "|---|---|---|---|---|---|---|---|---|---|"
    cat "$ROWS"
    echo
    cat "$DETAILS"
  } > "$REPORT"
  REPORTED=1
}
det() { printf '%s\n' "$@" >> "$DETAILS"; }
# tl <event> <ms> <fault ms>: one timeline row
tl() { [[ -n $2 ]] && det "| $1 | $(hms "$2") | +$(s "$3" "$2") s |"; return 0; }
# row <drill> <fault> <detected> <back> <recovered> <down> <data loss> <result> <notes>
row() { printf '| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |\n' "$(date +%Y-%m-%d)" "$@" >> "$ROWS"; }
# down_calc <fault ms> <until ms>: sets DOWN ("<s> s (<failed>/<total> failed)") and DETECT_MS (first failure)
down_calc() {
  local first last bad total
  read -r first last bad total < <(probe_stats "$1" "$2")
  DETECT_MS=""
  if [[ $first == - ]]; then
    DOWN="0 s (0/$total failed)"
  else
    DETECT_MS=$first
    DOWN="$(($(s "$first" "$last") + 1)) s ($bad/$total failed)"
  fi
}
# Clears what one drill measured, so nothing leaks into the next.
reset_times() { T_READY="" T_REC="" DETECT_MS="" DOWN="" DATA=""; }
data_before() { db_counts > "$WORK/counts-before" || die "could not read the database counts before the drill"; }
# data_after: counts again, sets DATA; 1 when data was lost or could not be read
data_after() {
  if ! db_counts > "$WORK/counts-after" 2>/dev/null; then
    DATA="not measured (databases not readable after the drill)"
    return 1
  fi
  data_loss "$WORK/counts-before" "$WORK/counts-after"
}
result_of() {
  if [[ $1 == PASS ]]; then echo PASS; else FAILED=1; echo "**FAIL**"; fi
}

# ---------------------------------------------------------------- drill: pod / rabbitmq
# kill_pod <drill> <label selector> <what>
kill_pod() {
  local drill=$1 label=$2 what=$3 pod t0 t_back="" result=PASS notes=""
  step "Drill: $drill ($what)"
  reset_times
  baseline "$drill"
  pod=$(kubectl -n "$NS" get pods -l "$label" --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')
  [[ -n $pod ]] || die "no running pod for $label"
  pod_uids "$label" > "$WORK/uids"
  restarts > "$WORK/restarts-before"
  if [[ $drill == rabbitmq ]]; then
    queues > "$WORK/queues-before" || die "could not list the RabbitMQ queues (rabbitmqctl in rabbitmq-0)"
  fi
  data_before
  PROBE=$WORK/probe-$drill.txt
  : > "$PROBE"
  probe_start "$IP"
  sleep 5 # a few good answers before the fault

  t0=$(now_ms)
  kubectl -n "$NS" delete pod "$pod" --wait=false ${GRACE:+--grace-period="$GRACE"}
  echo "deleted $pod at $(hms "$t0")"

  if wait_for "$TIMEOUT" new_pod_ready "$label" "$WORK/uids"; then
    t_back=$(now_ms)
    echo "new pod Ready after $(s "$t0" "$t_back") s"
  else
    result=FAIL notes="no new Ready pod in $TIMEOUT s"
  fi
  if [[ $result == PASS ]] && ! recover; then
    result=FAIL notes="not all Ready and healthy in $TIMEOUT s"
  fi
  local t_cons=""
  if [[ $drill == rabbitmq && $result == PASS ]]; then
    if wait_for 180 queues_consumed; then t_cons=$(now_ms); else result=FAIL notes="a queue is missing or has no consumer 180 s after recovery"; fi
    queues > "$WORK/queues-after" || true
  fi
  sleep 3
  probe_stop
  restarts > "$WORK/restarts-after"
  data_after || result=FAIL

  local n dropped=""
  down_calc "$t0" "${T_REC:-$(now_ms)}"
  n=$(restarted_count "$WORK/restarts-before" "$WORK/restarts-after")
  notes="${notes:+$notes; }$n other pod(s) restarted"
  if [[ $drill == rabbitmq ]]; then
    dropped=$(dropped_events $((($(now_ms) - t0) / 1000 + 10)) "$WORK/restarts-before" "$WORK/restarts-after")
    DATA="$DATA; events not published: $dropped"
  fi
  echo "data loss: $DATA"
  echo "recovered after $([[ -n $T_REC ]] && s "$t0" "$T_REC" || echo '?') s; down $DOWN"

  row "$drill" "\`kubectl delete pod $pod\`" \
    "$([[ -n $DETECT_MS ]] && echo "$(s "$t0" "$DETECT_MS") s" || echo "not seen")" \
    "$([[ -n $t_back ]] && echo "$(s "$t0" "$t_back") s" || echo "–")" \
    "$([[ -n $T_REC ]] && echo "**$(s "$t0" "$T_REC") s**" || echo "–")" \
    "$DOWN" "$DATA" "$(result_of "$result")" "$notes"

  det "## $drill: $what" "" "| Event | Time | From the fault |" "|---|---|---|"
  tl "\`$pod\` deleted" "$t0" "$t0"
  tl "first /api/health not 200" "$DETECT_MS" "$t0"
  tl "new pod Ready" "$t_back" "$t0"
  tl "all Deployments and StatefulSets Ready" "$T_READY" "$t0"
  tl "/api/health 200 (3 in a row)" "$T_REC" "$t0"
  tl "all 4 queues have a consumer" "$t_cons" "$t0"
  det "" "Data loss: $DATA" ""
  det "Pods restarted or replaced:" ""
  restart_changes "$WORK/restarts-before" "$WORK/restarts-after" >> "$DETAILS"
  if [[ $drill == rabbitmq ]]; then
    det "" "Queues (name, messages, consumers), before → after:" "" '```'
    join -a1 -a2 -e '-' -o '0,1.2,1.3,2.2,2.3' "$WORK/queues-before" "$WORK/queues-after" 2>/dev/null \
      | awk '{ printf "%-32s %s msg, %s consumers  ->  %s msg, %s consumers\n", $1, $2, $3, $4, $5 }' >> "$DETAILS" || true
    det '```'
  fi
  det ""
}

# ---------------------------------------------------------------- drill: node
drill_node() {
  local what t0 t_drained="" t_reboot="" t_node="" t_unc="" result=PASS notes="" old_boot
  if [[ -n $DRAIN && -n $REBOOT ]]; then what="drain, reboot, uncordon"
  elif [[ -n $REBOOT ]]; then what="hard reboot, not drained"
  else what="drain and uncordon, no reboot"; fi
  step "Drill: node ($what)"
  reset_times
  baseline node
  old_boot=$(boot_id)
  restarts > "$WORK/restarts-before"
  data_before
  PROBE=$WORK/probe-node.txt
  : > "$PROBE"
  probe_start "$IP"
  sleep 5

  t0=$(now_ms)
  if [[ -n $DRAIN ]]; then
    CORDONED=1
    if kubectl drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout=300s; then
      t_drained=$(now_ms)
    else
      result=FAIL notes="drain did not finish in 300 s"
    fi
  fi
  if [[ -n $REBOOT ]]; then
    t_reboot=$(now_ms)
    aws ec2 reboot-instances --instance-ids "$INSTANCE_ID"
    echo "reboot sent at $(hms "$t_reboot"); waiting for the node to boot again"
    if wait_for "$TIMEOUT" node_back "$old_boot"; then
      t_node=$(now_ms)
    else
      result=FAIL notes="${notes:+$notes; }node not back in $TIMEOUT s"
    fi
  fi
  if [[ -n $DRAIN ]] && wait_for 300 api_up && kubectl uncordon "$NODE"; then
    CORDONED="" t_unc=$(now_ms)
  fi
  [[ -z $CORDONED ]] || { result=FAIL notes="${notes:+$notes; }uncordon failed"; }
  if [[ $result == PASS ]] && ! recover; then
    result=FAIL notes="not all Ready and healthy in $TIMEOUT s"
  fi
  sleep 3
  probe_stop
  restarts > "$WORK/restarts-after" || true
  data_after || result=FAIL
  echo "data loss: $DATA"

  down_calc "$t0" "${T_REC:-$(now_ms)}"
  echo "recovered after $([[ -n $T_REC ]] && s "$t0" "$T_REC" || echo '?') s; down $DOWN"
  row node "$what" \
    "$([[ -n $DETECT_MS ]] && echo "$(s "$t0" "$DETECT_MS") s" || echo "not seen")" \
    "$([[ -n $t_node ]] && echo "$(s "$t0" "$t_node") s" || echo "–")" \
    "$([[ -n $T_REC ]] && echo "**$(s "$t0" "$T_REC") s**" || echo "–")" \
    "$DOWN" "$DATA" "$(result_of "$result")" "$notes"

  det "## node: $what" "" "| Event | Time | From the fault |" "|---|---|---|"
  tl "$([[ -n $DRAIN ]] && echo "drain started" || echo "reboot sent")" "$t0" "$t0"
  tl "first /api/health not 200" "$DETECT_MS" "$t0"
  tl "drain finished (all pods evicted)" "$t_drained" "$t0"
  [[ -n $DRAIN ]] && tl "reboot sent" "$t_reboot" "$t0"
  tl "node Ready, new boot" "$t_node" "$t0"
  tl "node uncordoned" "$t_unc" "$t0"
  tl "all Deployments and StatefulSets Ready" "$T_READY" "$t0"
  tl "/api/health 200 (3 in a row)" "$T_REC" "$t0"
  det "" "Data loss: $DATA" ""
  det "Pods restarted or replaced:" ""
  restart_changes "$WORK/restarts-before" "$WORK/restarts-after" >> "$DETAILS"
  det ""
}

# ---------------------------------------------------------------- drill: stopstart
drill_stopstart() {
  local t0 t_stopped="" t_start="" t_running="" t_node="" result=PASS notes="" old_boot old_ip=$IP
  step "Drill: stopstart (stop the instance, start it again)"
  reset_times
  baseline stopstart
  old_boot=$(boot_id)
  data_before
  PROBE=$WORK/probe-stopstart.txt
  : > "$PROBE"
  probe_start "$IP"
  sleep 5

  t0=$(now_ms)
  STOPPED=1
  aws ec2 stop-instances --instance-ids "$INSTANCE_ID" >/dev/null
  prod_close_tunnel
  echo "stop sent at $(hms "$t0")"
  aws ec2 wait instance-stopped --instance-ids "$INSTANCE_ID" || die "the instance did not stop in 10 minutes"
  t_stopped=$(now_ms)
  probe_stop
  echo "stopped after $(s "$t0" "$t_stopped") s; starting"

  t_start=$(now_ms)
  aws ec2 start-instances --instance-ids "$INSTANCE_ID" >/dev/null
  aws ec2 wait instance-running --instance-ids "$INSTANCE_ID" || die "the instance is not running 10 minutes after the start"
  STOPPED=""
  t_running=$(now_ms)
  IP=$(prod_public_ip)
  echo "running after $(s "$t_start" "$t_running") s; new public IP $IP (was $old_ip)"
  probe_start "$IP"

  if wait_for "$TIMEOUT" node_back "$old_boot"; then t_node=$(now_ms); else result=FAIL notes="node not back in $TIMEOUT s"; fi
  if [[ $result == PASS ]] && ! recover; then
    result=FAIL notes="not all Ready and healthy in $TIMEOUT s"
  fi
  sleep 3
  probe_stop
  data_after || result=FAIL
  echo "data loss: $DATA"
  notes="${notes:+$notes; }stopped in $(s "$t0" "$t_stopped") s; recovery counted from the start; IP changed: $([[ $IP != "$old_ip" ]] && echo yes || echo no)"

  down_calc "$t0" "${T_REC:-$(now_ms)}"
  echo "recovered $([[ -n $T_REC ]] && s "$t_start" "$T_REC" || echo '?') s after the start"
  row stopstart "\`aws ec2 stop-instances\`, then \`start-instances\`" "–" \
    "$([[ -n $t_node ]] && echo "$(s "$t_start" "$t_node") s" || echo "–")" \
    "$([[ -n $T_REC ]] && echo "**$(s "$t_start" "$T_REC") s**" || echo "–")" \
    "$DOWN" "$DATA" "$(result_of "$result")" "$notes"

  det "## stopstart" "" "| Event | Time | From the start |" "|---|---|---|"
  det "| stop sent | $(hms "$t0") | – |"
  tl "instance stopped" "$t_stopped" "$t_stopped"
  tl "start sent" "$t_start" "$t_start"
  tl "instance running (IP $IP)" "$t_running" "$t_start"
  tl "node Ready, new boot" "$t_node" "$t_start"
  tl "all Deployments and StatefulSets Ready" "$T_READY" "$t_start"
  tl "/api/health 200 (3 in a row)" "$T_REC" "$t_start"
  det "" "Data loss: $DATA" ""
}

# ---------------------------------------------------------------- drill: daily (observe only)
drill_daily() {
  local launch t_launch t_node last name kind ready at result=PASS notes="" h
  step "Drill: daily (the last start, observed)"
  launch=$(aws ec2 describe-instances --instance-ids "$INSTANCE_ID" --query 'Reservations[0].Instances[0].LaunchTime' --output text)
  t_launch=$(($(date -d "$launch" +%s) * 1000))
  t_node=$(($(date -d "$(kubectl get node "$NODE" -o jsonpath='{.status.conditions[?(@.type=="Ready")].lastTransitionTime}')" +%s) * 1000))
  # Pods of Deployments and StatefulSets (owner ReplicaSet or StatefulSet): "<name> <ms Ready since>".
  : > "$WORK/daily-pods"
  while read -r name kind ready at; do
    [[ $kind == ReplicaSet || $kind == StatefulSet ]] || continue
    if [[ $ready != True ]]; then result=FAIL notes="${notes:+$notes; }$name not Ready"; continue; fi
    echo "$name $(($(date -d "$at" +%s) * 1000))" >> "$WORK/daily-pods"
  done < <(kubectl -n "$NS" get pods --field-selector=status.phase=Running \
    -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.ownerReferences[0].kind} {.status.conditions[?(@.type=="Ready")].status} {.status.conditions[?(@.type=="Ready")].lastTransitionTime}{"\n"}{end}')
  sort -k2n -o "$WORK/daily-pods" "$WORK/daily-pods"
  last=$(awk 'END { print $2 }' "$WORK/daily-pods")
  [[ -n $last ]] || { result=FAIL notes="${notes:+$notes; }no Ready pod"; last=$t_launch; }
  # A pod Ready since before the start did not go through the restart: worth a look.
  while read -r name at; do
    ((at >= t_launch)) || notes="${notes:+$notes; }$name Ready since before the start"
  done < "$WORK/daily-pods"
  h=$(health)
  all_ready || { result=FAIL notes="${notes:+$notes; }not all Ready now"; }
  [[ $h == 200 ]] || result=FAIL
  notes="${notes:+$notes; }started $(date -d "$launch" '+%a %d %b %H:%M:%S'); /api/health $h now"

  row daily "none: the scheduled start, observed" "–" "$(s "$t_launch" "$t_node") s" \
    "**$(s "$t_launch" "$last") s**" "–" "not measured: no count from before the stop (see the stopstart drill)" "$(result_of "$result")" "$notes"
  det "## daily: the last start" "" "| Event | Time | From the start |" "|---|---|---|"
  tl "instance started (EC2 LaunchTime)" "$t_launch" "$t_launch"
  tl "node Ready" "$t_node" "$t_launch"
  while read -r name t; do tl "\`$name\` Ready" "$t" "$t_launch"; done < "$WORK/daily-pods"
  det "" "A pod restarted or released after the start moves its own time later: read the pods above." ""
}

# ---------------------------------------------------------------- access, checks, confirmation
step "PROD access"
prod_resolve
if [[ -n $needs_pc ]] && _prod_port_open; then
  die "a tunnel is already open on 127.0.0.1:$PROD_K8S_PORT. The node and stopstart drills must own their tunnel: close it, or set PROD_K8S_PORT to a free port"
fi
prod_open_tunnel
prod_kubeconfig
IP=$(prod_public_ip)
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
echo "public IP $IP, node $NODE"
for d in "${DRILLS[@]}"; do
  case $d in
    pod) kubectl -n "$NS" get deploy "$APP" >/dev/null || die "no Deployment $APP in $NS" ;;
    node) [[ -z $REBOOT ]] || ec2_allowed reboot-instances ;;
    stopstart) ec2_allowed stop-instances; ec2_allowed start-instances ;;
  esac
done
if [[ -z $YES && ${DRILLS[*]} != daily ]]; then
  echo
  echo "This breaks PROD on purpose: ${DRILLS[*]}. Part of PROD is down during each drill."
  read -r -p 'Type "drill" to go on: ' answer
  [[ $answer == drill ]] || die "cancelled"
fi

# ---------------------------------------------------------------- the drills
for d in "${DRILLS[@]}"; do
  case $d in
    pod) kill_pod pod "app.kubernetes.io/name=$APP" "$APP pod deleted" ;;
    rabbitmq) kill_pod rabbitmq "app.kubernetes.io/name=rabbitmq" "RabbitMQ pod deleted" ;;
    node) drill_node ;;
    stopstart) drill_stopstart ;;
    daily) drill_daily ;;
  esac
done

# ---------------------------------------------------------------- report
write_report

step "Done"
cat "$ROWS"
echo "Report: $REPORT"
[[ -z $FAILED ]]
