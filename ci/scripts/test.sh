#!/usr/bin/env bash
# Lint and unit tests for each changed service, before anything is built (must-have 4, "tested").
#
#   ci/scripts/test.sh [<service> ...]        default: the services in reports/changed.txt
#
# Runs in Docker, in each service's Dockerfile `test` stage, so the Jenkins VM needs no Node or Python:
#   Node services            ESLint + node:test
#   notification-service     ruff + pytest
#   frontend                 skipped (no unit tests; the smoke test covers it through nginx)
# The test stage starts from the same base image as the runtime image, but the runtime image does not
# depend on it: the image that goes to DEV and PROD holds no dev dependencies and no tests.
#
# Reports, archived by Jenkins: reports/test/<service>/{lint.txt,lint-exit,test-exit,junit.xml}
# Fails when lint or a test fails in any service, after every service has run (one run shows all failures).
source "$(dirname "$0")/lib.sh"
need docker

load_services "$@"; list=("${LIST[@]}")
((${#list[@]})) || { echo "nothing to test"; exit 0; }

export DOCKER_BUILDKIT=1   # --output and cache mounts need BuildKit
failed=()
summary=()
for svc in "${list[@]}"; do
  if [[ $svc == frontend ]]; then
    summary+=("$(printf '  %-22s skipped (no unit tests)' "$svc")")
    continue
  fi
  out="$REPORTS/test/$svc"
  rm -rf "$out"; mkdir -p "$out"
  step "lint + unit tests: $svc"
  # --progress=plain shows the test output in the Jenkins log.
  if ! docker build --progress=plain --target test-report --output "type=local,dest=$out" "$(context_of "$svc")"; then
    summary+=("$(printf '  %-22s ERROR: the test stage did not run' "$svc")")
    failed+=("$svc"); continue
  fi
  lint=$(cat "$out/lint-exit" 2>/dev/null || echo missing)
  tests=$(cat "$out/test-exit" 2>/dev/null || echo missing)
  verdict() { [[ $1 == 0 ]] && echo ok || echo "FAIL ($1)"; }
  summary+=("$(printf '  %-22s lint %-10s tests %s' "$svc" "$(verdict "$lint")" "$(verdict "$tests")")")
  [[ $lint == 0 && $tests == 0 ]] || failed+=("$svc")
done

step "summary (commit $SHA)"
printf '%s\n' "${summary[@]}" | tee "$REPORTS/test/summary.txt"
((${#failed[@]} == 0)) || die "lint or unit tests failed: ${failed[*]} (details in reports/test/<service>/)"
echo "all lint and unit tests passed"
