#!/usr/bin/env bash
# Smoke test: does CityCare work for a user, end to end? Run after every DEV and PROD rollout.
#
#   SMOKE_USER=... SMOKE_PASSWORD=... ci/scripts/smoke-test.sh <base URL>
#   e.g. ci/scripts/smoke-test.sh http://127.0.0.1          (DEV, through Traefik in the VM)
#
# Checks, through the frontend's nginx exactly like a browser:
#   1. GET  /health              nginx answers
#   2. GET  /api/health          the gateway and every service (and their databases) are up
#   3. POST /api/auth/login      the smoke user can log in and gets a token        (auth, Mongo)
#   4. GET  /api/doctors         an authenticated call through the gateway works    (appointment, MySQL)
# /api/health is retried for up to 90 s, because pods may still be warming up after a rollout.
#
# The password goes to curl on stdin and the token in a header read from stdin: neither is ever
# on a command line or printed. Response bodies are not printed (they can hold personal data).
source "$(dirname "$0")/lib.sh"
need curl

BASE=${1:?usage: smoke-test.sh <base URL>}
BASE=${BASE%/}
: "${SMOKE_USER:?set SMOKE_USER (Jenkins credential citycare-dev-smoke-user)}"
: "${SMOKE_PASSWORD:?set SMOKE_PASSWORD (Jenkins credential citycare-dev-smoke-user)}"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
failures=0
check() { # <name> <expected> <actual>
  if [[ $3 == "$2" ]]; then printf '  ok    %-28s %s\n' "$1" "$3"
  else printf '  FAIL  %-28s got %s, want %s\n' "$1" "$3" "$2"; failures=$((failures + 1)); fi
}
# Prints the HTTP status ("000" when there is no answer: curl still writes -w then).
code() { curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 "$@" || true; }

step "Smoke test $BASE (commit $SHA)"

check "GET /health" 200 "$(code "$BASE/health")"

for i in $(seq 1 10); do
  c=$(code "$BASE/api/health")
  [[ $c == 200 ]] && break
  [[ $i == 10 ]] || sleep 9
done
check "GET /api/health" 200 "$c"
if [[ $c != 200 ]]; then
  # Names of the services that are not up; no personal data in this response.
  grep -oE '"[a-z-]+":\{"status":"(down|degraded)"' "$TMP/body" | sed 's/^/        /' || true
fi

esc() { sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' <<<"$1"; }
c=$(printf '{"email":"%s","password":"%s"}' "$(esc "$SMOKE_USER")" "$(esc "$SMOKE_PASSWORD")" \
  | code -X POST -H 'Content-Type: application/json' --data-binary @- "$BASE/api/auth/login")
check "POST /api/auth/login" 200 "$c"
token=$(grep -oE '"token":"[^"]+"' "$TMP/body" | cut -d'"' -f4 || true)
[[ -n $token ]] || { [[ $c != 200 ]] || check "login returns a token" yes no; }

if [[ -n $token ]]; then
  c=$(printf 'Authorization: Bearer %s\n' "$token" | code -H @- "$BASE/api/doctors")
  check "GET /api/doctors" 200 "$c"
fi
unset token

echo
((failures == 0)) || die "smoke test failed: $failures check(s)"
echo "smoke test passed"
