#!/usr/bin/env bash
# Release the approved images to PROD, smoke-test PROD, and roll back on any failure.
#
#   SMOKE_USER=... SMOKE_PASSWORD=... ci/scripts/deploy-prod.sh [<service> ...]
#                                              default: the services in reports/changed.txt
#
# 1. Opens ONE SSM tunnel to the k3s API (k3s/prod/lib/access.sh) and keeps it for all the steps.
# 2. Remembers the image each service runs now (reports/prod-previous.txt).
# 3. Runs k3s/prod/deploy.sh --tag <sha> --only <services>: secrets from SSM, manifests re-applied,
#    the ECR digest of <sha> for these services; every other service keeps its image.
# 4. Smoke test through `kubectl port-forward svc/frontend` over the tunnel, so it works whatever
#    allowed_ingress_cidrs says.
# 5. If 3 or 4 fails: put the remembered images back (no downtime: maxUnavailable 0), wait for the
#    rollouts, and fail the build.
#
# Needs: AWS credentials in the env (Jenkins credential aws-citycare), aws + session-manager-plugin,
# kubectl, curl. The images must already be in ECR (ci/scripts/push-ecr.sh).
source "$(dirname "$0")/lib.sh"
# shellcheck source=../../k3s/prod/lib/access.sh
source "$REPO_ROOT/k3s/prod/lib/access.sh"
need aws session-manager-plugin kubectl curl

NS=citycare-prod
LOCAL_PORT=${SMOKE_LOCAL_PORT:-18080}
PREVIOUS="$REPORTS/prod-previous.txt"

load_services "$@"; list=("${LIST[@]}")
((${#list[@]})) || { echo "nothing to deploy"; exit 0; }
only=$(IFS=,; echo "${list[*]}")

step "PROD access"
prod_resolve
export INSTANCE_ID ALERT_ROLE_ARN SNS_TOPIC_ARN   # so deploy.sh uses the same values
PF_PID=""
cleanup() {
  [[ -n $PF_PID ]] && kill "$PF_PID" 2>/dev/null
  prod_close_tunnel
}
trap cleanup EXIT
prod_open_tunnel
prod_kubeconfig

# ---------------------------------------------------------------- remember
: > "$PREVIOUS"
for svc in "${list[@]}"; do
  img=$(kubectl -n "$NS" get deployment "$svc" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
  [[ -n $img ]] && echo "$svc $img" >> "$PREVIOUS"
done

rollback() {
  step "PROD rollback"
  if [[ ! -s $PREVIOUS ]]; then
    echo "no earlier images to go back to (first release of these services); nothing rolled back" >&2
    return 1
  fi
  sed 's/^/  /' "$PREVIOUS"
  local svc img failed=()
  while read -r svc img; do kubectl -n "$NS" set image "deployment/$svc" "$svc=$img"; done < "$PREVIOUS"
  while read -r svc _; do
    kubectl -n "$NS" rollout status "deployment/$svc" --timeout=300s || failed+=("$svc")
  done < "$PREVIOUS"
  ((${#failed[@]} == 0)) || { echo "still not ready after rollback: ${failed[*]}" >&2; return 1; }
  echo "rolled back"
}

smoke() {
  kubectl -n "$NS" port-forward svc/frontend "$LOCAL_PORT:80" >/dev/null 2>&1 &
  PF_PID=$!
  for _ in $(seq 1 20); do
    (exec 3<>"/dev/tcp/127.0.0.1/$LOCAL_PORT") 2>/dev/null && break
    sleep 1
  done
  local rc=0
  SMOKE_ENV=prod bash "$REPO_ROOT/ci/scripts/smoke-test.sh" "http://127.0.0.1:$LOCAL_PORT" || rc=$?
  kill "$PF_PID" 2>/dev/null || true
  PF_PID=""
  return $rc
}

# ---------------------------------------------------------------- release
step "Deploy $SHA to PROD: $only"
if ! bash "$REPO_ROOT/k3s/prod/deploy.sh" --tag "$SHA" --only "$only"; then
  rollback || true
  die "the PROD deploy failed; the earlier images were put back"
fi

if ! smoke; then
  rollback || true
  die "the PROD smoke test failed; the earlier images were put back"
fi

step "Released to PROD"
kubectl -n "$NS" get deploy -o custom-columns=SERVICE:.metadata.name,IMAGE:.spec.template.spec.containers[0].image,READY:.status.readyReplicas
