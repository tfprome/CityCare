#!/usr/bin/env bash
# Rollback drill in DEV (WBS 3.2.5): release a broken image while synthetic appointment requests run,
# roll it back with `kubectl rollout undo`, and record the error rate of those requests, how long the
# rollback took, and the image IDs before, during and after.
#
#   ci/scripts/rollback-drill.sh [--service <name>] [--check]
#     --service <name>  the Deployment to break (default appointment-service)
#     --check           preflight and BEFORE only: logs in, records the images, changes nothing
#   Env: SMOKE_USER       login for the requests (default admin@hcm.local)
#        SMOKE_PASSWORD   asked for when not set; never on a command line or printed
#        BASE_URL         default http://127.0.0.1 (Traefik in the DEV VM)
#        ROLLOUT_TIMEOUT  seconds the broken rollout may try before it counts as failed (default 90)
#        SETTLE_SECONDS   traffic before the release and after the rollback (default 30)
#
# Run it inside the DEV VM (k3s, Docker and the repo at /vagrant are there). From Windows or WSL:
#   vagrant ssh -c 'cd /vagrant && bash ci/scripts/rollback-drill.sh'      or: make drill-rollback
#
# Steps:
#   1. Preflight: the Deployment is Ready; the login and both requests answer 200.
#   2. BEFORE: Deployment image and revision, pod, k3s image digest, Docker image ID.
#   3. Synthetic traffic in the background, read-only, about 3-5 requests a second, through Traefik and the
#      api-gateway like a browser: GET /api/appointments and GET /api/doctors (both appointment-service).
#   4. The broken release: an image FROM the running one that exits at start, imported into k3s and set
#      with `kubectl set image`. The new pod crash-loops and never becomes Ready.
#      maxUnavailable 0 keeps the old pod serving the whole time.
#   5. `kubectl rollout status --timeout=$ROLLOUT_TIMEOUT` fails: the failure is detected. The broken pod
#      is recorded while that wait runs, so the rollback starts right at detection.
#   6. `kubectl rollout undo`, then `rollout status` until it is Ready again: the rollback time.
#   7. AFTER: the same fields as BEFORE, after SETTLE_SECONDS more traffic. The broken image is deleted.
#
# Evidence: reports/rollback-drill/<run id>/ (git-ignored): summary.md (PASS/FAIL, timeline, error rate,
# images; ready to paste into Redmine), before.txt, failed.txt, after.txt, events.txt, rollout.txt and
# traffic.log (one line per request: epoch ms, endpoint, HTTP status, seconds; no response bodies).
#
# It changes only the chosen Deployment, for about 2-3 minutes, and no data. If it is stopped half way,
# the trap puts the BEFORE image back. It does not call deploy-dev.sh: that script may decide on a full
# DEV deploy (reports/dev-full.txt) and delete the namespace.
source "$(dirname "$0")/lib.sh"

SVC=appointment-service
CHECK_ONLY=false
while (($#)); do
  case $1 in
    --service) SVC=${2:?--service needs a name}; shift 2 ;;
    --check) CHECK_ONLY=true; shift ;;
    -h|--help) sed -n '2,/^source/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
[[ " ${APPS[*]} " == *" $SVC "* ]] || die "'$SVC' is not one of: ${APPS[*]}"
need kubectl docker curl awk sort

# In the VM, kubectl (k3s) reads /etc/rancher/k3s/k3s.yaml, which only root can read. Use the user's copy.
if [[ -z ${KUBECONFIG:-} && -r $HOME/.kube/config ]]; then export KUBECONFIG=$HOME/.kube/config; fi

NS=$DEV_NS
BASE=${BASE_URL:-http://127.0.0.1}; BASE=${BASE%/}
TIMEOUT=${ROLLOUT_TIMEOUT:-90}; TIMEOUT=${TIMEOUT%s}
[[ $TIMEOUT =~ ^[0-9]+$ && $TIMEOUT -gt 0 ]] || die "ROLLOUT_TIMEOUT must be a number of seconds"
SETTLE=${SETTLE_SECONDS:-30}
SMOKE_USER=${SMOKE_USER:-admin@hcm.local}
ENDPOINTS=(/api/appointments /api/doctors)

RUN_ID=$(date -u +%Y%m%d-%H%M%S)$($CHECK_ONLY && echo -check || true)
DIR="$REPORTS/rollback-drill/$RUN_ID"
mkdir -p "$DIR"
TRAFFIC="$DIR/traffic.log"

k() { kubectl -n "$NS" "$@"; }
now_ms() { date +%s%3N; }
clock() { echo "$(date -u -d "@$(($1 / 1000))" +%H:%M:%S).$(printf '%03d' $(($1 % 1000)))"; }
secs() { awk -v d="$1" 'BEGIN { printf "%.1f", d / 1000 }'; }
put() { echo "$2=$3" >> "$1"; printf '  %-16s %s\n' "$2" "$3"; }
get() { sed -n "s/^$2=//p" "$1" | tail -n 1; }

# record <file> <image to look for>: the Deployment and the newest pod that runs that image.
record() {
  local f=$1 want=$2 line="" pod="" ready="" restarts="" waiting="" id=""
  : > "$f"
  put "$f" image "$(k get deploy "$SVC" -o jsonpath='{.spec.template.spec.containers[0].image}')"
  put "$f" revision "$(k get deploy "$SVC" -o jsonpath='{.metadata.annotations.deployment\.kubernetes\.io/revision}')"
  put "$f" ready_replicas "$(k get deploy "$SVC" -o jsonpath='{.status.readyReplicas}')/$(k get deploy "$SVC" -o jsonpath='{.spec.replicas}')"
  # name|image|ready|restarts|waiting reason|imageID, newest pod last ("|" keeps empty fields in place)
  line=$(k get pods -l "app.kubernetes.io/name=$SVC" --sort-by=.metadata.creationTimestamp -o \
    jsonpath='{range .items[*]}{.metadata.name}{"|"}{.spec.containers[0].image}{"|"}{.status.containerStatuses[0].ready}{"|"}{.status.containerStatuses[0].restartCount}{"|"}{.status.containerStatuses[0].state.waiting.reason}{"|"}{.status.containerStatuses[0].imageID}{"\n"}{end}' \
    | awk -F'|' -v img="$want" '$2 == img || $2 == "docker.io/library/" img' | tail -n 1)
  IFS='|' read -r pod _ ready restarts waiting id <<<"$line" || true
  put "$f" pod "${pod:--}"
  put "$f" pod_ready "${ready:--}"
  put "$f" pod_restarts "${restarts:--}"
  put "$f" pod_waiting "${waiting:--}"
  put "$f" k3s_image_id "${id:--}"
  put "$f" docker_image_id "$(docker image inspect -f '{{.Id}}' "$want" 2>/dev/null || echo "not in Docker")"
}

# ---------------------------------------------------------------- cleanup (also on Ctrl-C or an error)
STATUS_PID=""
STATE=idle            # released: the broken image is set and not yet rolled back
TRAFFIC_PID=""
BAD=""
BEFORE_IMAGE=""
CONTAINER=""
stop_traffic() {
  [[ -n $TRAFFIC_PID ]] || return 0
  kill "$TRAFFIC_PID" 2>/dev/null || true
  wait "$TRAFFIC_PID" 2>/dev/null || true
  TRAFFIC_PID=""
}
remove_bad_image() {
  [[ -n $BAD ]] || return 0
  docker image rm "$BAD" >/dev/null 2>&1 || true
  sudo -n k3s ctr images rm "docker.io/library/$BAD" >/dev/null 2>&1 || true
}
cleanup() {
  local rc=$?
  stop_traffic
  [[ -z $STATUS_PID ]] || kill "$STATUS_PID" 2>/dev/null || true
  if [[ $STATE == released ]]; then
    echo "stopped half way: putting $BEFORE_IMAGE back on $SVC" >&2
    k set image "deployment/$SVC" "$CONTAINER=$BEFORE_IMAGE" >/dev/null \
      && k rollout status "deployment/$SVC" --timeout=300s \
      || echo "PUT BACK FAILED. Run: kubectl -n $NS rollout undo deployment/$SVC" >&2
  fi
  remove_bad_image
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# ---------------------------------------------------------------- 1. preflight
step "Preflight: $SVC in $NS, requests to $BASE"
kubectl get namespace "$NS" >/dev/null 2>&1 || die "namespace $NS does not exist (kubectl context: $(kubectl config current-context 2>/dev/null))"
BEFORE_IMAGE=$(k get deploy "$SVC" -o jsonpath='{.spec.template.spec.containers[0].image}') \
  || die "deployment $SVC is missing in $NS"
CONTAINER=$(k get deploy "$SVC" -o jsonpath='{.spec.template.spec.containers[0].name}')
[[ $BEFORE_IMAGE != *:drill-bad-* ]] || die "$SVC runs a drill image ($BEFORE_IMAGE): an earlier drill did not finish. Run: kubectl -n $NS rollout undo deployment/$SVC"
ready=$(k get deploy "$SVC" -o jsonpath='{.status.readyReplicas}')
want=$(k get deploy "$SVC" -o jsonpath='{.spec.replicas}')
[[ ${ready:-0} -ge 1 && ${ready:-0} == "$want" ]] || die "$SVC is not Ready ($ready/$want): fix that before the drill"
docker image inspect "$BEFORE_IMAGE" >/dev/null 2>&1 \
  || die "$BEFORE_IMAGE is not in Docker, so the broken image cannot be built from it"
sudo -n -l k3s ctr images import - >/dev/null 2>&1 || die "needs passwordless sudo for 'k3s ctr images import -'"
echo "  $SVC runs $BEFORE_IMAGE ($ready/$want Ready)"

if [[ -z ${SMOKE_PASSWORD:-} ]]; then
  [[ -t 0 ]] || die "set SMOKE_PASSWORD (no terminal to ask for it)"
  read -rsp "Password for $SMOKE_USER: " SMOKE_PASSWORD; echo
fi
esc() { sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' <<<"$1"; }
body=$(curl -s --max-time 15 -X POST -H 'Content-Type: application/json' --data-binary @- "$BASE/api/auth/login" \
  < <(printf '{"email":"%s","password":"%s"}' "$(esc "$SMOKE_USER")" "$(esc "$SMOKE_PASSWORD")")) || true
TOKEN=$(grep -oE '"token":"[^"]+"' <<<"$body" | cut -d'"' -f4 || true)
unset body SMOKE_PASSWORD
[[ -n $TOKEN ]] || die "login as $SMOKE_USER at $BASE/api/auth/login failed"
echo "  logged in as $SMOKE_USER"

# One request; prints "<status> <seconds>". The token goes in a header read from stdin.
request() {
  local out
  out=$(curl -s -o /dev/null -w '%{http_code} %{time_total}' --max-time 5 -H @- "$BASE$1" \
    < <(printf 'Authorization: Bearer %s\n' "$TOKEN")) || true
  echo "${out:-000 0}"
}
for ep in "${ENDPOINTS[@]}"; do
  read -r code _ < <(request "$ep")
  [[ $code == 200 ]] || die "GET $ep answered $code, want 200: DEV is not healthy enough for the drill"
  echo "  GET $ep 200"
done

# ---------------------------------------------------------------- 2. BEFORE
step "BEFORE"
record "$DIR/before.txt" "$BEFORE_IMAGE"
if $CHECK_ONLY; then
  step "Check passed; nothing was changed. Run without --check for the drill."
  echo "  $DIR/before.txt"
  exit 0
fi

# ---------------------------------------------------------------- 3. synthetic traffic
traffic() {
  local ep code t start
  while :; do
    for ep in "${ENDPOINTS[@]}"; do
      start=$(now_ms)
      read -r code t < <(request "$ep")
      echo "$start $ep $code $t" >> "$TRAFFIC"
    done
    sleep 0.3
  done
}
: > "$TRAFFIC"
traffic &
TRAFFIC_PID=$!
T_START=$(now_ms)
step "Synthetic traffic started ($(clock "$T_START") UTC); ${SETTLE}s of normal traffic first"
sleep "$SETTLE"

# ---------------------------------------------------------------- 4. the broken release
BAD="${IMAGE_PREFIX}${SVC}:drill-bad-${RUN_ID}"
step "Building the broken release $BAD"
printf '%s\n' \
  "FROM $BEFORE_IMAGE" \
  "LABEL citycare.drill=rollback citycare.drill.run=$RUN_ID" \
  "ENTRYPOINT [\"sh\", \"-c\", \"echo 'rollback drill: this release is broken on purpose' >&2; exit 1\"]" \
  | docker build -q -t "$BAD" - >/dev/null
docker save "$BAD" | sudo -n k3s ctr images import - >/dev/null
echo "  imported into k3s"

step "Releasing $BAD (kubectl set image)"
T_DEPLOY=$(now_ms)
k set image "deployment/$SVC" "$CONTAINER=$BAD"
STATE=released

# ---------------------------------------------------------------- 5. detect
# `rollout status` waits in the background. Meanwhile, as soon as the broken pod has crashed once, it is
# recorded (the rollback deletes it), so the undo can start the moment the failure is detected.
step "Waiting up to ${TIMEOUT}s for the rollout"
k rollout status "deployment/$SVC" --timeout="${TIMEOUT}s" > "$DIR/rollout.txt" 2>&1 &
STATUS_PID=$!
for _ in $(seq 1 "$TIMEOUT"); do
  restarts=$(k get pods -l "app.kubernetes.io/name=$SVC" -o \
    jsonpath="{range .items[?(@.spec.containers[0].image=='$BAD')]}{.status.containerStatuses[0].restartCount}{end}" 2>/dev/null || true)
  [[ ${restarts:-0} -ge 1 ]] && break
  kill -0 "$STATUS_PID" 2>/dev/null || break
  sleep 1
done
step "FAILED RELEASE (recorded while the rollout waits)"
record "$DIR/failed.txt" "$BAD"
bad_pod=$(get "$DIR/failed.txt" pod)
{
  echo "## pods during the failed release"; k get pods -l "app.kubernetes.io/name=$SVC" -o wide
  echo "## replica sets during the failed release"; k get rs -l "app.kubernetes.io/name=$SVC" -o wide
  echo "## log of the broken pod ($bad_pod)"; k logs "$bad_pod" --tail=5 2>&1 || true
} > "$DIR/events.txt"
if wait "$STATUS_PID"; then
  STATUS_PID=""
  cat "$DIR/rollout.txt"
  die "the broken release became Ready: the drill cannot prove anything (the trap puts the old image back)"
fi
STATUS_PID=""
T_DETECT=$(now_ms)
cat "$DIR/rollout.txt"
echo "  failure detected at $(clock "$T_DETECT") UTC"

# ---------------------------------------------------------------- 6. roll back
step "Rolling back (kubectl rollout undo)"
T_RB_START=$(now_ms)
k rollout undo "deployment/$SVC"
STATE=undone
k rollout status "deployment/$SVC" --timeout=300s 2>&1 | tee -a "$DIR/rollout.txt" \
  || { STATE=released; die "the rollback did not become Ready within 300s"; }
T_RB_END=$(now_ms)
STATE=rolled_back
echo "  rolled back at $(clock "$T_RB_END") UTC, $(secs $((T_RB_END - T_RB_START))) s after the undo"
{
  echo "## rollout history after the rollback"; k rollout history "deployment/$SVC"
  echo "## events of the broken pod ($bad_pod)"
  k get events --sort-by=.lastTimestamp --field-selector "involvedObject.name=$bad_pod" 2>/dev/null || true
} >> "$DIR/events.txt"

# ---------------------------------------------------------------- 7. AFTER
step "${SETTLE}s of traffic after the rollback"
sleep "$SETTLE"
stop_traffic
T_END=$(now_ms)
step "AFTER"
record "$DIR/after.txt" "$BEFORE_IMAGE"
remove_bad_image
bad_left=$( { docker image ls -q "$BAD"; sudo -n k3s ctr images ls -q | grep -F "$BAD" || true; } | wc -l)

# ---------------------------------------------------------------- summary
# stats <from ms> <to ms>: "<requests> <failed> <error %> <p95 ms> <max ms>"
stats() {
  local counts lat
  counts=$(awk -v a="$1" -v b="$2" '$1 >= a && $1 <= b { n++; if ($3 !~ /^2[0-9][0-9]$/) e++ }
    END { printf "%d %d %.2f", n, e, (n ? 100 * e / n : 0) }' "$TRAFFIC")
  lat=$(awk -v a="$1" -v b="$2" '$1 >= a && $1 <= b { printf "%d\n", $4 * 1000 }' "$TRAFFIC" | sort -n \
    | awk '{ v[NR] = $1 } END { if (!NR) { print "0 0"; exit } i = int(NR * 0.95 + 0.999); print v[i], v[NR] }')
  echo "$counts $lat"
}
read -r all_n all_e all_pct all_p95 all_max < <(stats "$T_START" "$T_END")
read -r win_n win_e win_pct win_p95 win_max < <(stats "$T_DEPLOY" "$T_RB_END")
by_status=$(awk '$3 !~ /^2[0-9][0-9]$/ { c[$3]++ } END { for (s in c) printf "%s%s x %d", (n++ ? ", " : ""), s, c[s] }' "$TRAFFIC")
rate=$(awk -v n="$all_n" -v d=$((T_END - T_START)) 'BEGIN { printf "%.1f", (d ? n * 1000 / d : 0) }')

B="$DIR/before.txt" F="$DIR/failed.txt" A="$DIR/after.txt"
pass() { if "$@"; then echo PASS; else echo FAIL; fi; }
c_errors=$(pass test "$all_e" -eq 0)
c_same=$(pass test "$(get "$A" image)|$(get "$A" k3s_image_id)" = "$(get "$B" image)|$(get "$B" k3s_image_id)")
failed_ready=$(get "$F" ready_replicas)
c_kept=FAIL
[[ $(get "$F" pod_ready) != true && ${failed_ready%%/*} -ge 1 ]] 2>/dev/null && c_kept=PASS
c_clean=$(pass test "$bad_left" -eq 0)

row() { echo "| $1 | \`$(get "$2" image)\` | $(get "$2" revision) | $(get "$2" pod) | \`$(get "$2" k3s_image_id)\` | \`$(get "$2" docker_image_id)\` |"; }
since() { local d=$(($1 - T_DEPLOY)); if ((d < 0)); then echo "-$(secs $((-d))) s"; else echo "+$(secs "$d") s"; fi; }

cat > "$DIR/summary.md" <<EOF
# Rollback drill, DEV, run $RUN_ID

\`$SVC\` in \`$NS\` (DEV VM), repo commit \`$SHA\`. Redmine #660905, WBS 3.2.5.

A broken image (it exits at start) was released with \`kubectl set image\` while synthetic read-only
requests ran: \`GET /api/appointments\` and \`GET /api/doctors\` as \`$SMOKE_USER\`, through Traefik and the
api-gateway, about $rate per second. The rollout did not finish within ${TIMEOUT} s, and it was rolled back with
\`kubectl rollout undo\`. The Deployment uses \`maxUnavailable: 0, maxSurge: 1\`.

## Result

| Check | Result | Detail |
|---|---|---|
| No failed synthetic request | $c_errors | $all_e of $all_n failed (${by_status:-none}) |
| After the rollback the same image runs as before | $c_same | \`$(get "$A" image)\`, same k3s digest |
| The broken release never served; the old pod kept serving | $c_kept | at detection: broken pod Ready=$(get "$F" pod_ready), $(get "$F" pod_waiting), $(get "$F" pod_restarts) restarts; Deployment $(get "$F" ready_replicas) Ready |
| Broken image deleted from Docker and k3s | $c_clean | |

**Rollback time: $(secs $((T_RB_END - T_RB_START))) s** (from \`kubectl rollout undo\` until the rollout was complete).
**Time to recover: $(secs $((T_RB_END - T_DEPLOY))) s** (from the bad release until the rollback was complete; this
includes the ${TIMEOUT} s the rollout was given before it counted as failed).

## Timeline (UTC, $(date -u -d "@$((T_START / 1000))" +%Y-%m-%d))

| Step | Time | From the release |
|---|---|---|
| Synthetic traffic started | $(clock "$T_START") | $(since "$T_START") |
| Broken release (\`kubectl set image\`) | $(clock "$T_DEPLOY") | +0.0 s |
| Failure detected (\`rollout status\` timed out) | $(clock "$T_DETECT") | $(since "$T_DETECT") |
| Rollback started (\`kubectl rollout undo\`) | $(clock "$T_RB_START") | $(since "$T_RB_START") |
| Rollback complete (\`rollout status\` OK) | $(clock "$T_RB_END") | $(since "$T_RB_END") |
| Synthetic traffic stopped | $(clock "$T_END") | $(since "$T_END") |

## Synthetic requests

| Window | Requests | Failed | Error rate | p95 | Max |
|---|---|---|---|---|---|
| Whole run | $all_n | $all_e | $all_pct % | $all_p95 ms | $all_max ms |
| Bad release (release until rollback complete) | $win_n | $win_e | $win_pct % | $win_p95 ms | $win_max ms |

## Images

| | Deployment image | Revision | Pod | k3s image ID (digest) | Docker image ID |
|---|---|---|---|---|---|
$(row Before "$B")
$(row "Failed release" "$F")
$(row After "$A")

\`rollout undo\` brings back the template of the revision before; Kubernetes gives it the next revision number.

Files in \`reports/rollback-drill/$RUN_ID/\`: before.txt, failed.txt, after.txt, events.txt (rollout history,
replica sets, events and log of the broken pod), rollout.txt, traffic.log (one line per request:
epoch ms, endpoint, HTTP status, seconds).
EOF

step "Summary: reports/rollback-drill/$RUN_ID/summary.md"
cat "$DIR/summary.md"
[[ "$c_errors $c_same $c_kept $c_clean" != *FAIL* ]] || die "the drill has a FAIL (see the summary)"
