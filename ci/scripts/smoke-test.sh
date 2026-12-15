#!/usr/bin/env bash
# API smoke test: does CityCare work for a user, end to end? Run after every DEV and PROD rollout;
# a failure makes the pipeline put the earlier images back (ci/Jenkinsfile, ci/scripts/deploy-prod.sh).
#
#   SMOKE_USER=... SMOKE_PASSWORD=... [SMOKE_ENV=dev|prod] ci/scripts/smoke-test.sh <base URL>
#   e.g. ci/scripts/smoke-test.sh http://127.0.0.1          (DEV, through Traefik in the VM)
#
# Every request goes through the frontend's nginx and the api-gateway, exactly like a browser.
# One read-only call per service, so it is safe to run against PROD (it changes no data):
#   1. GET  /health                         nginx answers
#   2. GET  /api/health                     the gateway and every service (and their databases) are up
#   3. POST /api/auth/login                 the smoke user logs in and gets a token     auth-service, MongoDB
#   4. GET  /api/auth/me                    the token is accepted                        auth-service
#   5. GET  /api/doctors                    doctor directory                             appointment-service, MySQL
#   6. GET  /api/patients                   patient list (admin)                         patient-service, MongoDB
#   7. GET  /api/invoices/summary           billing figures (admin)                      billing-service, MySQL
#   8. GET  /api/notifications/unread-count the user's inbox                            notification-service (Python), MongoDB
# And what must NOT work (must-have 7):
#   9. GET  /api/doctors without a token    401: the API is not open
#  10. GET  /api/patients with a bad token  401: forged tokens are refused
#  11. GET  /api/internal/users             404: service-to-service endpoints are not exposed
# 6 and 7 need an admin smoke user (DEV default admin@hcm.local). With another role they are skipped
# with a warning, not failed.
#
# /api/health is retried for up to 90 s, because pods may still be warming up after a rollout.
# The password goes to curl on stdin and the token in a header read from stdin: neither is ever on a
# command line or printed. Response bodies are not printed (they can hold personal data).
# Result table: reports/smoke-<SMOKE_ENV>.txt (archived by Jenkins as evidence).
source "$(dirname "$0")/lib.sh"
need curl

BASE=${1:?usage: smoke-test.sh <base URL>}
BASE=${BASE%/}
: "${SMOKE_USER:?set SMOKE_USER (Jenkins credential citycare-dev-smoke-user)}"
: "${SMOKE_PASSWORD:?set SMOKE_PASSWORD (Jenkins credential citycare-dev-smoke-user)}"
SMOKE_ENV=${SMOKE_ENV:-manual}
REPORT="$REPORTS/smoke-$SMOKE_ENV.txt"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
failures=0
skipped=0
: > "$REPORT"
line() { printf '%s\n' "$*" | tee -a "$REPORT"; }

# Runs curl; sets CODE ("000" when there is no answer) and MS (response time in ms).
call() {
  local out
  CODE=unset MS=0
  out=$(curl -s -o "$TMP/body" -w '%{http_code} %{time_total}' --max-time 15 "$@" || true)
  CODE=${out%% *}
  MS=$(awk -v t="${out##* }" 'BEGIN { printf "%d", t * 1000 }')
}
# check <name> <expected status>: compares with the last call()
check() {
  if [[ $CODE == "$2" ]]; then line "$(printf '  ok    %-40s %s  %5d ms' "$1" "$CODE" "$MS")"
  else line "$(printf '  FAIL  %-40s got %s, want %s' "$1" "$CODE" "$2")"; failures=$((failures + 1)); fi
}
skip() { line "$(printf '  skip  %-40s %s' "$1" "$2")"; skipped=$((skipped + 1)); }
# Authenticated GET: the header comes from stdin, so the token is never on a command line.
# Input redirection, not a pipe: a pipe would run call() in a subshell and lose CODE and MS.
get_auth() { call -H @- "$BASE$2" < <(printf 'Authorization: Bearer %s\n' "$1"); }

line "Smoke test $BASE  env=$SMOKE_ENV  commit=$SHA  $(date -Is)"

# ---------------------------------------------------------------- the site and every service's health
call "$BASE/health"; check "GET /health (nginx)" 200

for i in $(seq 1 10); do
  call "$BASE/api/health"
  [[ $CODE == 200 ]] && break
  [[ $i == 10 ]] || sleep 9
done
check "GET /api/health (all services)" 200
if [[ $CODE != 200 ]]; then
  # Names of the services that are not up; no personal data in this response.
  grep -oE '"[a-z-]+":\{"status":"(down|degraded)"' "$TMP/body" | sed 's/^/        /' | tee -a "$REPORT" || true
fi

# ---------------------------------------------------------------- log in
esc() { sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' <<<"$1"; }
call -X POST -H 'Content-Type: application/json' --data-binary @- "$BASE/api/auth/login" \
  < <(printf '{"email":"%s","password":"%s"}' "$(esc "$SMOKE_USER")" "$(esc "$SMOKE_PASSWORD")")
check "POST /api/auth/login" 200
token=$(grep -oE '"token":"[^"]+"' "$TMP/body" | cut -d'"' -f4 || true)
role=$(grep -oE '"role":"[a-z]+"' "$TMP/body" | head -1 | cut -d'"' -f4 || true)
rm -f "$TMP/body"
if [[ -z $token && $CODE == 200 ]]; then line "  FAIL  login returned no token"; failures=$((failures + 1)); fi

# ---------------------------------------------------------------- one read-only call per service
if [[ -n $token ]]; then
  get_auth "$token" /api/auth/me;                      check "GET /api/auth/me (auth)" 200
  get_auth "$token" /api/doctors;                      check "GET /api/doctors (appointment)" 200
  if [[ $role == admin ]]; then
    get_auth "$token" /api/patients;                   check "GET /api/patients (patient)" 200
    get_auth "$token" /api/invoices/summary;           check "GET /api/invoices/summary (billing)" 200
  else
    skip "GET /api/patients (patient)" "smoke user is '${role:-unknown}', not admin"
    skip "GET /api/invoices/summary (billing)" "smoke user is '${role:-unknown}', not admin"
  fi
  get_auth "$token" /api/notifications/unread-count;   check "GET /api/notifications/unread-count" 200
else
  line "  FAIL  no token: the authenticated checks did not run"; failures=$((failures + 1))
fi
unset token

# ---------------------------------------------------------------- what must be refused
call "$BASE/api/doctors";                                   check "no token -> 401 (/api/doctors)" 401
get_auth "not.a.valid-token" /api/patients;                 check "bad token -> 401 (/api/patients)" 401
call "$BASE/api/internal/users";                            check "internal API hidden -> 404" 404

line ""
if ((failures)); then
  line "smoke test FAILED: $failures check(s)$( ((skipped)) && echo ", $skipped skipped")"
  die "smoke test failed: $failures check(s)"
fi
line "smoke test passed$( ((skipped)) && echo " ($skipped skipped)")"
