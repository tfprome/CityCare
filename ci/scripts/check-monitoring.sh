#!/usr/bin/env bash
# Checks the Prometheus rules of the monitoring stack before they are deployed (k3s/monitoring/rules):
#   promtool check rules   every rules/*.yaml parses and every expression is valid
#   promtool test rules    the unit tests in rules/tests/*.yaml pass (alerts fire when they should, and
#                          stay quiet when they should; SLO numbers are right)
#
#   ci/scripts/check-monitoring.sh
#
# Runs promtool from the same Prometheus image as the cluster (k3s/monitoring/10-prometheus.yaml), so the
# Jenkins VM needs only Docker. Jenkins runs it in stage "Monitoring DEV", before deploy.sh dev: a broken
# rule stops the build before DEV and before the PROD approval.
# Report, archived by Jenkins: reports/monitoring-rules.txt
source "$(dirname "$0")/lib.sh"
need docker

MON="$REPO_ROOT/k3s/monitoring"
IMAGE=$(sed -n 's/^ *image: *\(prom\/prometheus:.*\)$/\1/p' "$MON/10-prometheus.yaml" | head -1)
[[ -n $IMAGE ]] || die "no prom/prometheus image found in k3s/monitoring/10-prometheus.yaml"
compgen -G "$MON/rules/*.yaml" >/dev/null || die "no rule files in k3s/monitoring/rules"

step "promtool ($IMAGE): check and test the rules"
# The repo is mounted read-only; the globs are expanded inside the container.
if docker run --rm --entrypoint sh -v "$MON:/m:ro" -w /m/rules "$IMAGE" -c \
     'promtool check rules *.yaml && echo && promtool test rules tests/*.yaml' 2>&1 \
     | tee "$REPORTS/monitoring-rules.txt"; then
  echo "rules ok"
else
  die "Prometheus rules are invalid or their tests fail (details above and in reports/monitoring-rules.txt)"
fi
