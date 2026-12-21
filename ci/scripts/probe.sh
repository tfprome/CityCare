#!/usr/bin/env bash
# Probe for release and rollback tests (#660905): asks the gateway the same two questions every second, the
# way a browser would, and logs every answer with a timestamp. Runs until Ctrl-C, then writes a summary.
#
#   ci/scripts/probe.sh <base URL> [--label <name>]
#     <base URL>      DEV, inside the VM:  http://127.0.0.1
#                     PROD, from your PC:  terraform -chdir=infra/terraform/prod output -raw prod_url
#     --label <name>  added to the run folder name, e.g. --label prod-run2
#   Env: SMOKE_USER      login for the authenticated request (default admin@hcm.local)
#        SMOKE_PASSWORD  asked for when not set; never on a command line or printed
#        PROBE_INTERVAL  seconds per round (default 1)
#
# Every round, through Traefik -> nginx -> api-gateway:
#   GET /api/health    no login; the gateway asks every service's /health (only Ready pods answer)
#   GET /api/doctors   with the token; served by appointment-service, the service the drill breaks
# A request fails when the answer is not 2xx, or there is no answer within 5 s (logged as status 000).
# A 401 on /api/doctors (token expired) logs in again and repeats the request once.
#
# Marks: while it runs, type a short note and press Enter ("merged PR B", "clicked Approve") and it is
# saved with the time in events.log, so the summary has the steps of the test next to the requests.
#
# Output: reports/probe/<run id>/ (git-ignored)
#   probe.log    one line per request: <UTC time> <epoch ms> <endpoint> <HTTP status> <seconds>
#   events.log   start, stop, marks and re-logins, one per line: <UTC time> <epoch ms> <text>
#   summary.md   totals, error rate, p95 and max per endpoint, every failure window, the marks.
#                Ready to paste into Redmine.
# Read-only: it changes nothing anywhere. No response bodies are saved.
source "$(dirname "$0")/lib.sh"
need curl awk sort date

BASE=""
LABEL=""
while (($#)); do
  case $1 in
    --label) LABEL=${2:?--label needs a name}; shift 2 ;;
    -h|--help) sed -n '2,/^source/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "unknown option: $1 (see --help)" ;;
    *) [[ -z $BASE ]] || die "only one base URL"; BASE=$1; shift ;;
  esac
done
[[ -n $BASE ]] || die "usage: probe.sh <base URL> [--label <name>] (see --help)"
BASE=${BASE%/}
INTERVAL=${PROBE_INTERVAL:-1}
[[ $INTERVAL =~ ^[0-9]+([.][0-9]+)?$ ]] || die "PROBE_INTERVAL must be a number of seconds"
SMOKE_USER=${SMOKE_USER:-admin@hcm.local}
ENDPOINTS=(/api/health /api/doctors)

RUN_ID=$(date -u +%Y%m%d-%H%M%S)${LABEL:+-$LABEL}
DIR="$REPORTS/probe/$RUN_ID"
mkdir -p "$DIR"
LOG="$DIR/probe.log"
EVENTS="$DIR/events.log"
: > "$LOG"
: > "$EVENTS"

now_ms() { date +%s%3N; }
iso() { date -u -d "@$(($1 / 1000))" +%Y-%m-%dT%H:%M:%S."$(printf '%03d' $(($1 % 1000)))"Z; }
event() { local t; t=$(now_ms); echo "$(iso "$t") $t $*" >> "$EVENTS"; }

# ---------------------------------------------------------------- login
if [[ -z ${SMOKE_PASSWORD:-} ]]; then
  [[ -t 0 ]] || die "set SMOKE_PASSWORD (no terminal to ask for it)"
  read -rsp "Password for $SMOKE_USER: " SMOKE_PASSWORD; echo
fi
esc() { sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' <<<"$1"; }
TOKEN=""
login() {
  local body
  body=$(curl -s --max-time 15 -X POST -H 'Content-Type: application/json' --data-binary @- "$BASE/api/auth/login" \
    < <(printf '{"email":"%s","password":"%s"}' "$(esc "$SMOKE_USER")" "$(esc "$SMOKE_PASSWORD")")) || true
  TOKEN=$(grep -oE '"token": *"[^"]+"' <<<"$body" | cut -d'"' -f4 || true)
  [[ -n $TOKEN ]]
}
login || die "login as $SMOKE_USER at $BASE/api/auth/login failed"
echo "logged in as $SMOKE_USER at $BASE"

# One request; prints "<status> <seconds>". The token goes in a header read from stdin.
request() {
  local out
  if [[ $1 == /api/health ]]; then
    out=$(curl -s -o /dev/null -w '%{http_code} %{time_total}' --max-time 5 "$BASE$1") || true
  else
    out=$(curl -s -o /dev/null -w '%{http_code} %{time_total}' --max-time 5 -H @- "$BASE$1" \
      < <(printf 'Authorization: Bearer %s\n' "$TOKEN")) || true
  fi
  echo "${out:-000 0}"
}

# ---------------------------------------------------------------- loop
STOP=false
trap 'STOP=true' INT TERM
T_START=$(now_ms)
event "probe started: $BASE as $SMOKE_USER, every ${INTERVAL}s"
echo "probing ${ENDPOINTS[*]} every ${INTERVAL}s; log: $LOG"
if [[ -t 0 ]]; then
  echo "type a note + Enter to mark a step (e.g. 'merged PR B'); Ctrl-C to stop and write the summary"
else
  echo "Ctrl-C (or SIGTERM) to stop and write the summary"
fi

n=0 failed=0 last_report=$T_START
while ! $STOP; do
  round=$(now_ms)
  for ep in "${ENDPOINTS[@]}"; do
    start=$(now_ms)
    read -r code t < <(request "$ep")
    if [[ $code == 401 && $ep != /api/health ]] && ! $STOP; then
      if login; then event "re-login after 401 on $ep"; else event "re-login FAILED after 401 on $ep"; fi
      start=$(now_ms)
      read -r code t < <(request "$ep")
    fi
    $STOP && break          # Ctrl-C also stops curl: that request is not a real answer, so it is not logged
    echo "$(iso "$start") $start $ep $code $t" >> "$LOG"
    n=$((n + 1))
    if [[ ! $code =~ ^2[0-9][0-9]$ ]]; then
      failed=$((failed + 1))
      echo "  $(iso "$start")  FAIL  $ep  HTTP $code  (${t}s)"
    fi
  done
  $STOP && break
  if (($(now_ms) - last_report >= 30000)); then
    last_report=$(now_ms)
    echo "  $(date -u +%H:%M:%S)Z  $n requests, $failed failed"
  fi
  # Wait out the rest of the round. On a terminal the wait reads a mark instead of sleeping.
  wait_s=$(awk -v i="$INTERVAL" -v d=$(($(now_ms) - round)) 'BEGIN { w = i - d / 1000; printf "%.3f", (w > 0 ? w : 0) }')
  if [[ -t 0 ]]; then
    if IFS= read -r -t "$wait_s" note 2>/dev/null; then
      if [[ -n $note ]]; then event "mark: $note"; echo "  marked: $note"; fi
      # A mark ends the wait early; sleep the rest so the rate stays the same.
      rest=$(awk -v i="$INTERVAL" -v d=$(($(now_ms) - round)) 'BEGIN { w = i - d / 1000; printf "%.3f", (w > 0 ? w : 0) }')
      sleep "$rest" 2>/dev/null || true
    fi
  else
    sleep "$wait_s" 2>/dev/null || true
  fi
done
trap - INT TERM
T_END=$(now_ms)
event "probe stopped"
unset SMOKE_PASSWORD TOKEN

# ---------------------------------------------------------------- summary
secs() { awk -v d="$1" 'BEGIN { printf "%.1f", d / 1000 }'; }

# per_endpoint <endpoint or "">: "<requests> <failed> <error %> <p95 ms> <max ms>"
per_endpoint() {
  local counts lat
  counts=$(awk -v ep="$1" 'ep == "" || $3 == ep { n++; if ($4 !~ /^2[0-9][0-9]$/) e++ }
    END { printf "%d %d %.2f", n, e, (n ? 100 * e / n : 0) }' "$LOG")
  lat=$(awk -v ep="$1" 'ep == "" || $3 == ep { printf "%d\n", $5 * 1000 }' "$LOG" | sort -n \
    | awk '{ v[NR] = $1 } END { if (!NR) { print "0 0"; exit } i = int(NR * 0.95 + 0.999); print v[i], v[NR] }')
  echo "$counts $lat"
}
read -r all_n all_e all_pct all_p95 all_max < <(per_endpoint "")

by_status=$(awk '$4 !~ /^2[0-9][0-9]$/ { c[$3 " HTTP " $4]++ } END { for (k in c) printf "%s x %d\n", k, c[k] }' "$LOG" | sort)

# Failure windows: consecutive failed requests of one endpoint, until its next success.
windows=$(awk '
  function close_w(ep) { printf "| %s | %s | %s | %.1f s | %d |\n", ep, s_iso[ep], e_iso[ep], (e_ms[ep] - s_ms[ep]) / 1000, cnt[ep]; delete open[ep] }
  { ep = $3 }
  $4 !~ /^2[0-9][0-9]$/ { if (!(ep in open)) { open[ep] = 1; s_iso[ep] = $1; s_ms[ep] = $2; cnt[ep] = 0 }
                          e_iso[ep] = $1; e_ms[ep] = $2; cnt[ep]++; next }
  (ep in open) { close_w(ep) }
  END { for (ep in open) close_w(ep) }' "$LOG" | sort -t'|' -k3)

{
  echo "# Probe $RUN_ID"
  echo
  echo "Base URL \`$BASE\`, user \`$SMOKE_USER\`, one round every ${INTERVAL} s: \`GET /api/health\` (no login) and"
  echo "\`GET /api/doctors\` (with a token). A request fails when the answer is not 2xx, or when there is no answer"
  echo "within 5 s (status 000). Times are UTC. Repo commit \`$SHA\`."
  echo
  echo "From $(iso "$T_START") to $(iso "$T_END") ($(secs $((T_END - T_START))) s)."
  echo
  echo "## Result"
  echo
  echo "**$all_n requests, $all_e failed ($all_pct %).**"
  echo
  echo "| Endpoint | Requests | Failed | Error rate | p95 | Max |"
  echo "|---|---|---|---|---|---|"
  for ep in "${ENDPOINTS[@]}"; do
    read -r n_ e_ pct_ p95_ max_ < <(per_endpoint "$ep")
    echo "| \`GET $ep\` | $n_ | $e_ | $pct_ % | $p95_ ms | $max_ ms |"
  done
  echo "| **All** | $all_n | $all_e | $all_pct % | $all_p95 ms | $all_max ms |"
  echo
  echo "## Failures"
  echo
  if [[ -z $windows ]]; then
    echo "None."
  else
    echo "By endpoint and status:"
    echo
    sed 's/^/- /' <<<"$by_status"
    echo
    echo "Windows (failed requests in a row, until that endpoint answered 2xx again):"
    echo
    echo "| Endpoint | First failure | Last failure | Length | Failed requests |"
    echo "|---|---|---|---|---|"
    echo "$windows"
    echo
    echo "Why: _fill in, e.g. \"the bad version was Ready and served /api/doctors until the smoke test caught it\"._"
  fi
  echo
  echo "## Steps marked during the probe"
  echo
  echo "| Time (UTC) | Event |"
  echo "|---|---|"
  awk '{ t = $1; $1 = ""; $2 = ""; sub(/^  /, ""); printf "| %s | %s |\n", t, $0 }' "$EVENTS"
  echo
  echo "Files in \`reports/probe/$RUN_ID/\`: probe.log (one line per request: UTC time, epoch ms, endpoint,"
  echo "HTTP status, seconds), events.log, summary.md."
} > "$DIR/summary.md"

step "Summary: reports/probe/$RUN_ID/summary.md"
cat "$DIR/summary.md"
