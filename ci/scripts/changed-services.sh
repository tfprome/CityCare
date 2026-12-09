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
# DEV full apply: when the DEV namespace does not exist yet (first build, rebuilt VM) or k3s/dev/**
# changed, reports/dev-full.txt gets the reason and all 7 services are released. deploy-dev.sh then
# runs k3s/dev/deploy.sh, which needs every image at this commit's tag. The namespace check runs
# only when KUBECONFIG is set (the Jenkinsfile passes the DEV kubeconfig).
source "$(dirname "$0")/lib.sh"

BASE=${1:-${GIT_PREVIOUS_SUCCESSFUL_COMMIT:-}}
OUT="$REPORTS/changed.txt"
FULL="$REPORTS/dev-full.txt"
rm -f "$FULL"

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

# Does DEV need everything applied, not just new images?
full=""
if [[ -n ${KUBECONFIG:-} ]] && command -v kubectl >/dev/null \
   && ! kubectl get namespace citycare-dev >/dev/null 2>&1; then
  kubectl get --raw /readyz >/dev/null 2>&1 \
    || die "cannot reach the DEV cluster with KUBECONFIG, so cannot tell if DEV exists"
  full="DEV namespace citycare-dev does not exist yet"
elif [[ $reason == "changes since"* ]] \
   && git -C "$REPO_ROOT" diff --name-only "$BASE" HEAD | grep -q '^k3s/dev/'; then
  full="k3s/dev manifests changed"
fi
if [[ -n $full ]]; then
  echo "$full" > "$FULL"
  reason="$full: full DEV apply"
  printf '%s\n' "${APPS[@]}" > "$OUT"
fi

echo "Services to release ($reason), commit $SHA:"
if [[ -s $OUT ]]; then sed 's/^/  /' "$OUT"; else echo "  none: nothing to build or deploy"; fi
