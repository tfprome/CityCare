#!/usr/bin/env bash
# Which services does this commit change? Writes one name per line to reports/changed.txt.
#
#   ci/scripts/changed-services.sh [<base commit>]
#
# Base: the argument, else $GIT_PREVIOUS_SUCCESSFUL_COMMIT (set by Jenkins' Git plugin).
# All 7 services when BUILD_ALL=true, when there is no base (first build), or when the base is not in
# this clone's history (force-push, shallow clone): it is safer to rebuild everything than to miss one.
#
# services/<svc>/**  -> <svc>          frontend/**  -> frontend
# Anything else (docs, k3s/, ci/, infra/) changes no image, so nothing is rebuilt for it.
#
# DEV full deploy (deploy-dev.sh deletes DEV, then runs k3s/dev/deploy.sh): reports/dev-full.txt gets
# the reason and all 7 services are released, because deploy.sh needs every image at this commit's tag.
#   - DEV does not exist or is incomplete (an app Deployment is missing): checked when KUBECONFIG is set
#   - a k3s/dev manifest or script (*.yaml, *.sh) changed since the base (not README edits)
#   - there is no base (first build, or the base is not in this clone)
# A normal commit (DEV complete, k3s/dev unchanged) only releases the changed services.
#
# Monitoring stack (k3s/monitoring, its own namespace): reports/monitoring.txt gets the reason to deploy
# it, and then the "Monitoring DEV" and (after approval) "Monitoring PROD" stages run k3s/monitoring/deploy.sh:
#   - a file under k3s/monitoring changed since the base (not README edits)
#   - the monitoring namespace does not exist in DEV: checked when KUBECONFIG is set
#   - there is no base (first build, or the base is not in this clone)
source "$(dirname "$0")/lib.sh"

BASE=${1:-${GIT_PREVIOUS_SUCCESSFUL_COMMIT:-}}
OUT="$REPORTS/changed.txt"
FULL="$REPORTS/dev-full.txt"
MON="$REPORTS/monitoring.txt"
rm -f "$FULL" "$MON"

if [[ ${BUILD_ALL:-false} == true ]]; then
  reason="BUILD_ALL is set"
  printf '%s\n' "${APPS[@]}" > "$OUT"
elif [[ -z $BASE ]]; then
  reason="no earlier successful build"
  printf '%s\n' "${APPS[@]}" > "$OUT"
elif ! git -C "$REPO_ROOT" cat-file -e "$BASE^{commit}" 2>/dev/null; then
  reason="base $BASE is not in this clone"
  printf '%s\n' "${APPS[@]}" > "$OUT"
else
  reason="changes since ${BASE:0:12}"
  git -C "$REPO_ROOT" diff --name-only "$BASE" HEAD \
    | sed -nE -e 's#^services/([^/]+)/.*#\1#p' -e 's#^frontend/.*#frontend#p' \
    | sort -u \
    | while read -r s; do [[ " ${APPS[*]} " == *" $s "* ]] && echo "$s"; done > "$OUT" || true
fi

# Does DEV need a full deploy, not just new images?
full=""
if [[ -n ${KUBECONFIG:-} ]] && command -v kubectl >/dev/null; then
  full=$(dev_full_reason)
fi
if [[ -z $full ]]; then
  if [[ $reason == "changes since"* ]]; then
    git -C "$REPO_ROOT" diff --name-only "$BASE" HEAD | grep -qE '^k3s/dev/.*\.(ya?ml|sh)$' && full="k3s/dev manifests changed"
  elif [[ $reason != "BUILD_ALL is set" ]]; then
    full="$reason"   # no base to compare with
  fi
fi
if [[ -n $full ]]; then
  echo "$full" > "$FULL"
  reason="$full: full DEV deploy"
  printf '%s\n' "${APPS[@]}" > "$OUT"
fi

# Does the monitoring stack need a deploy?
mon=""
if [[ -n ${KUBECONFIG:-} ]] && command -v kubectl >/dev/null && ! kubectl get namespace monitoring >/dev/null 2>&1; then
  mon="the monitoring namespace does not exist in DEV"
elif [[ -n $BASE ]] && git -C "$REPO_ROOT" cat-file -e "$BASE^{commit}" 2>/dev/null; then
  # awk reads all of its input: grep -q in a pipe can end early and fail the pipe (pipefail).
  awk '/^k3s\/monitoring\// && !/\.md$/ { hit = 1 } END { exit !hit }' \
      < <(git -C "$REPO_ROOT" diff --name-only "$BASE" HEAD) && mon="k3s/monitoring changed"
else
  mon="no base to compare with"
fi
if [[ -n $mon ]]; then
  echo "$mon" > "$MON"
  echo "Monitoring stack: deploy ($mon)"
fi

echo "Services to release ($reason), commit $SHA:"
if [[ -s $OUT ]]; then sed 's/^/  /' "$OUT"; else echo "  none: nothing to build or deploy"; fi
