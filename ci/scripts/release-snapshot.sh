#!/usr/bin/env bash
# Snapshot of one service in DEV or PROD, for release and rollback tests (#660905): which image and digest
# runs, which pods and ReplicaSets exist (with their times), the rollout history and the recent events.
# Read-only: it changes nothing. Take one before, one during and one after a release.
#
#   ci/scripts/release-snapshot.sh dev|prod <service> <label> [--dir <folder>] [--sha <commit> ...]
#     <label>         before, during, after, ... (the file is <env>-<label>.txt)
#     --dir <folder>  where to write; default: the newest reports/probe/<run id>/ (ci/scripts/probe.sh),
#                     else reports/release-snapshots/
#     --sha <commit>  PROD only, repeatable: also print the ECR digest of <service>:<commit>, for example the
#                     last good and the bad commit
#
# Where to run it:
#   dev   inside the DEV VM: vagrant ssh -c 'cd /vagrant && bash ci/scripts/release-snapshot.sh dev appointment-service before'
#   prod  from your PC (WSL), like ci/scripts/deploy-prod.sh: AWS credentials, aws, session-manager-plugin,
#         kubectl. It opens one SSM tunnel to the k3s API (k3s/prod/lib/access.sh) and closes it at the end.
#
# Digests: PROD runs <ECR repo>@sha256:<digest>, so the Deployment image line IS the registry digest. DEV runs
# the image built in the VM; its k3s image ID is a local ID and is not comparable with the ECR digest.
source "$(dirname "$0")/lib.sh"
need kubectl awk

ENV_=${1:-}; SVC=${2:-}; LABEL=${3:-}
[[ $ENV_ == dev || $ENV_ == prod ]] && [[ -n $SVC && -n $LABEL ]] \
  || die "usage: release-snapshot.sh dev|prod <service> <label> [--dir <folder>] [--sha <commit> ...] (see the header)"
shift 3
[[ " ${APPS[*]} " == *" $SVC "* ]] || die "'$SVC' is not one of: ${APPS[*]}"
[[ $LABEL =~ ^[A-Za-z0-9._-]+$ ]] || die "the label may only hold letters, digits, '.', '_' and '-'"
OUT_DIR=""
SHAS=()
while (($#)); do
  case $1 in
    --dir) OUT_DIR=${2:?--dir needs a folder}; shift 2 ;;
    # ECR tags are the 12-character SHA (lib.sh), so a longer SHA is cut to 12.
    --sha) [[ ${2:-} =~ ^[0-9a-f]{12,40}$ ]] || die "--sha needs a commit SHA (12-40 hex characters)"; SHAS+=("${2:0:12}"); shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done
((${#SHAS[@]} == 0)) || [[ $ENV_ == prod ]] || die "--sha is for prod (DEV images are not in ECR)"

if [[ -z $OUT_DIR ]]; then
  OUT_DIR=$(ls -1d "$REPORTS"/probe/*/ 2>/dev/null | sort | tail -n 1 || true)
  OUT_DIR=${OUT_DIR%/}
  [[ -n $OUT_DIR ]] || OUT_DIR="$REPORTS/release-snapshots"
fi
mkdir -p "$OUT_DIR"
OUT="$OUT_DIR/$ENV_-$LABEL.txt"

# ---------------------------------------------------------------- cluster access
if [[ $ENV_ == dev ]]; then
  NS=$DEV_NS
  # In the VM, k3s.yaml is root-only; use the vagrant user's copy (as ci/scripts/rollback-drill.sh does).
  if [[ -z ${KUBECONFIG:-} && -r $HOME/.kube/config ]]; then export KUBECONFIG=$HOME/.kube/config; fi
  kubectl get namespace "$NS" >/dev/null 2>&1 \
    || die "cannot see namespace $NS (run this inside the DEV VM: vagrant ssh -c 'cd /vagrant && bash ci/scripts/release-snapshot.sh ...')"
else
  NS=citycare-prod
  # shellcheck source=../../k3s/prod/lib/access.sh
  source "$REPO_ROOT/k3s/prod/lib/access.sh"
  need aws session-manager-plugin
  trap prod_close_tunnel EXIT
  prod_resolve >&2
  prod_open_tunnel >&2
  prod_kubeconfig >&2
fi
k() { kubectl -n "$NS" "$@"; }
k get deployment "$SVC" >/dev/null || die "deployment $SVC is missing in $NS"
SEL="app.kubernetes.io/name=$SVC"

# ---------------------------------------------------------------- snapshot
{
  echo "# $ENV_ $SVC  label=$LABEL  taken $(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)  namespace $NS"
  echo
  echo "## Deployment"
  k get deployment "$SVC" -o jsonpath='image            {.spec.template.spec.containers[0].image}
revision         {.metadata.annotations.deployment\.kubernetes\.io/revision}
generation       {.metadata.generation} (observed {.status.observedGeneration})
replicas         wanted {.spec.replicas}, updated {.status.updatedReplicas}, ready {.status.readyReplicas}, available {.status.availableReplicas}, unavailable {.status.unavailableReplicas}
'
  echo "conditions:"
  k get deployment "$SVC" -o jsonpath='{range .status.conditions[*]}  {.type}={.status} {.reason} (last update {.lastUpdateTime}){"\n"}{end}'
  echo
  echo "## Pods (oldest first)"
  echo "name | image | ready | restarts | waiting reason | started (UTC) | image ID (digest)"
  k get pods -l "$SEL" --sort-by=.metadata.creationTimestamp -o \
    jsonpath='{range .items[*]}{.metadata.name}{" | "}{.spec.containers[0].image}{" | "}{.status.containerStatuses[0].ready}{" | "}{.status.containerStatuses[0].restartCount}{" | "}{.status.containerStatuses[0].state.waiting.reason}{" | "}{.metadata.creationTimestamp}{" | "}{.status.containerStatuses[0].imageID}{"\n"}{end}'
  echo
  echo "## ReplicaSets (oldest first): one per revision"
  echo "name | revision | wanted | ready | created (UTC) | image"
  k get rs -l "$SEL" --sort-by=.metadata.creationTimestamp -o \
    jsonpath='{range .items[*]}{.metadata.name}{" | "}{.metadata.annotations.deployment\.kubernetes\.io/revision}{" | "}{.spec.replicas}{" | "}{.status.readyReplicas}{" | "}{.metadata.creationTimestamp}{" | "}{.spec.template.spec.containers[0].image}{"\n"}{end}'
  echo
  echo "## Rollout history"
  k rollout history "deployment/$SVC" 2>&1 || true
  echo "## Events of $SVC (newest last, as long as Kubernetes keeps them: about 1 hour)"
  k get events --sort-by=.lastTimestamp \
    -o jsonpath='{range .items[*]}{.lastTimestamp}{"  "}{.involvedObject.kind}/{.involvedObject.name}{"  "}{.reason}{"  "}{.message}{"\n"}{end}' \
    | grep -F "/$SVC" | tail -n 30 || echo "(none)"
  if ((${#SHAS[@]})); then
    echo
    echo "## ECR digests ($(ecr_repo_of "$SVC"))"
    for s in "${SHAS[@]}"; do
      d=$(SHA=$s; ecr_digest_of "$SVC")
      echo "$s  ${d:-not in ECR}"
    done
  fi
} > "$OUT"

cat "$OUT"
step "Snapshot: ${OUT#"$REPO_ROOT"/}"
