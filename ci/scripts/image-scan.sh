#!/usr/bin/env bash
# Scan each new image with Trivy (must-have 4: security-checked). A CRITICAL finding that has a fix
# fails the build; HIGH findings are reported but do not block.
#
#   ci/scripts/image-scan.sh [<service> ...]   default: the services in reports/changed.txt
#
# Reports: reports/trivy-<service>.txt (table of HIGH and CRITICAL) for the Jenkins build page.
# Env: TRIVY_BLOCK (CRITICAL; set to "HIGH,CRITICAL" to be stricter).
source "$(dirname "$0")/lib.sh"
need trivy docker

BLOCK=${TRIVY_BLOCK:-CRITICAL}
load_services "$@"; list=("${LIST[@]}")
((${#list[@]})) || { echo "nothing to scan"; exit 0; }

failed=()
for svc in "${list[@]}"; do
  img=$(image_of "$svc")
  step "trivy $img"
  # 1. The report: everything HIGH and above, never fails.
  trivy image --quiet --scanners vuln --severity HIGH,CRITICAL --exit-code 0 \
    --format table --output "$REPORTS/trivy-$svc.txt" "$img"
  cat "$REPORTS/trivy-$svc.txt"
  # 2. The gate: only $BLOCK findings that have a fix (nothing to do about the others yet).
  if ! trivy image --quiet --scanners vuln --severity "$BLOCK" --ignore-unfixed --exit-code 1 \
       --format table --output /dev/null "$img"; then
    failed+=("$svc")
  fi
done

if ((${#failed[@]})); then
  die "fixable $BLOCK vulnerabilities in: ${failed[*]} (see reports/trivy-<service>.txt). Update the base image or the dependency."
fi
echo
echo "no fixable $BLOCK vulnerabilities"
