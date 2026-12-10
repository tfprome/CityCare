#!/usr/bin/env bash
# Secret scan with gitleaks (must-have 7: no secrets in code). Any finding fails the build.
#
#   ci/scripts/secret-scan.sh [<base commit>]
#
# Scans the commits since the base (the argument, else $GIT_PREVIOUS_SUCCESSFUL_COMMIT), or the whole
# history on the first build. Runs on every build, even when no service changed: a secret in a
# Terraform or k3s file is as bad as one in a service.
# Findings are redacted in the output; the JSON report goes to reports/gitleaks.json.
# A false positive is silenced with its fingerprint in .gitleaksignore at the repo root (reviewed in the PR).
source "$(dirname "$0")/lib.sh"
need gitleaks git

BASE=${1:-${GIT_PREVIOUS_SUCCESSFUL_COMMIT:-}}
args=(git "$REPO_ROOT" --redact --no-banner --exit-code 1
      --report-format json --report-path "$REPORTS/gitleaks.json")

if [[ -n $BASE ]] && git -C "$REPO_ROOT" cat-file -e "$BASE^{commit}" 2>/dev/null; then
  step "gitleaks: commits ${BASE:0:12}..$SHA"
  args+=(--log-opts "$BASE..HEAD")
else
  step "gitleaks: whole history"
fi

if gitleaks "${args[@]}"; then
  echo "no secrets found"
else
  die "gitleaks found secrets (redacted above; details in reports/gitleaks.json). Rotate any real secret at once."
fi
