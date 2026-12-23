#!/usr/bin/env bash
# Demo activity for the daily business report (#661126): there are no real customers. Run it by hand on a
# working day; the next morning's extract picks it up.
#
#   data/scripts/generate-activity.sh http://<host>      e.g. http://localhost:3000, or the PROD address
#
# Through the app's own API, like real users: books 2 visits per doctor in the next free slots, then
# completes some (billing raises the invoices), marks one no-show, cancels one, and pays some invoices.
# At least one invoice stays unpaid. The patients are "Demo Patient 1-3" (demo.patient.N@example.com).
#
# Needs: curl, jq. Env (defaults: the seed accounts of services/auth-service/src/seed.js):
#   RECEPTION_EMAIL, RECEPTION_PASSWORD, DOCTOR_PASSWORD, DEMO_PATIENT_PASSWORD
set -euo pipefail
usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }
case "${1:-}" in "" | -h | --help) usage; exit 2 ;; esac
API=${1%/}/api
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
for tool in curl jq; do command -v "$tool" >/dev/null || die "'$tool' is not installed"; done

# api <method> <path> <token> [json on stdin with "-"]: prints the body, fails on HTTP errors.
# Passwords and tokens go in on stdin, not on the command line.
api() {
  local method=$1 path=$2 token=$3 body=${4:-} out code
  out=$({
    printf 'url = "%s%s"\nrequest = "%s"\n' "$API" "$path" "$method"
    printf 'header = "Content-Type: application/json"\n'
    [[ -z $token ]] || printf 'header = "Authorization: Bearer %s"\n' "$token"
    [[ -z $body ]] || printf 'data = %s\n' "$(jq -c . <<<"$body" | jq -R .)"
  } | curl -sS --max-time 30 -w '\n%{http_code}' -K -) || die "$method $path: no answer from $API"
  code=${out##*$'\n'}
  out=${out%$'\n'*}
  [[ $code == 2* ]] || { echo "$method $path: HTTP $code: $(jq -r '.error // .' <<<"$out" 2>/dev/null | head -c 200)" >&2; return 1; }
  printf '%s' "$out"
}
login() { api POST /auth/login "" "$(jq -n --arg e "$1" --arg p "$2" '{email: $e, password: $p}')"; }

DESK=$(login "${RECEPTION_EMAIL:-reception@hcm.local}" "${RECEPTION_PASSWORD:-reception123}" | jq -r .token)

patients=()
for n in 1 2 3; do
  email=demo.patient.$n@example.com
  pw=${DEMO_PATIENT_PASSWORD:-demo-patient-$n}
  id=$(login "$email" "$pw" 2>/dev/null | jq -r '.user.id // empty') || id=""
  if [[ -z $id ]]; then
    id=$(api POST /auth/register "" "$(jq -n --arg n "Demo Patient $n" --arg e "$email" --arg p "$pw" \
      '{name: $n, email: $e, password: $p}')" | jq -r .user.id)
    sleep 3 # patient-service creates the profile from the event
  fi
  patients+=("$id")
done

today=$(TZ=Asia/Dhaka date +%F)
appointments=() # <id>:<doctor email>
n=0
while IFS=$'\t' read -r doctor email; do
  booked=0
  for offset in 0 1 2 3 4 5 6 7; do
    day=$(date -d "$today + $offset day" +%F)
    # The latest free slots, so a run by hand does not take the ones people try first.
    while read -r slot; do
      ((booked < 2)) || break
      # A patient cannot be in two places: on a clash the next patient is tried at the next slot.
      if id=$(api POST /appointments "$DESK" "$(jq -n --argjson d "$doctor" --arg day "$day" --arg t "$slot" \
          --arg p "${patients[$((n % 3))]}" '{doctorId: $d, date: $day, startTime: $t, patientUserId: $p, reason: "Demo visit"}')" \
          2>/dev/null | jq -er .id); then
        appointments+=("$id:$email")
        booked=$((booked + 1))
      fi
      n=$((n + 1))
    done < <(api GET "/doctors/$doctor/slots?date=$day" "$DESK" | jq -r '[.slots[] | select(.available) | .time] | reverse[]')
    ((booked < 2)) || break
  done
done < <(api GET /doctors "$DESK" | jq -r '.[] | [.id, .email] | @tsv')
((${#appointments[@]} >= 4)) || die "only ${#appointments[@]} visits could be booked"
echo "booked: ${#appointments[@]}"

# The first is a no-show, the second is cancelled, the last stays booked, the others are completed.
api PATCH "/appointments/${appointments[0]%%:*}/no-show" "$DESK" >/dev/null
api PATCH "/appointments/${appointments[1]%%:*}/cancel" "$DESK" '{"reason": "Demo cancellation"}' >/dev/null
echo "no-show: 1, cancelled: 1"
declare -A TOKEN=()
completed=()
for entry in "${appointments[@]:2:${#appointments[@]}-3}"; do
  email=${entry#*:}
  if [[ -z ${TOKEN[$email]:-} ]]; then
    TOKEN[$email]=$(login "$email" "${DOCTOR_PASSWORD:-doctor123}" | jq -r '.token // empty') || true
    [[ -n ${TOKEN[$email]} ]] || { echo "skipped a visit of $email: cannot log in"; continue; }
  fi
  api PATCH "/appointments/${entry%%:*}/complete" "${TOKEN[$email]}" '{"diagnosis": "Demo visit"}' >/dev/null
  completed+=("${entry%%:*}")
done
echo "completed: ${#completed[@]}"

sleep 5 # billing-service raises the invoices from the events
paid=0
ids=$(printf '%s\n' "${completed[@]}" | jq -Rsc 'split("\n") | map(select(. != ""))')
mapfile -t invoices < <(api GET '/invoices?status=unpaid' "$DESK" \
  | jq -r --argjson ids "$ids" '.[] | select((.appointmentId | tostring) as $a | $ids | index($a)) | .id')
for ((k = 0; k < ${#invoices[@]} - 1; k += 1)); do
  api POST "/invoices/${invoices[$k]}/pay" "$DESK" '{"method": "cash"}' >/dev/null
  paid=$((paid + 1))
done
echo "invoices: ${#invoices[@]}, paid: $paid, unpaid: $((${#invoices[@]} - paid))"
