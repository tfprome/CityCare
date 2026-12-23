#!/usr/bin/env bash
# Runs ON the PROD node, as root, through SSM Run Command (ci/scripts/lib.sh prod_on_node).
#
#   node-run.sh release --tag <sha> --only <a,b> --run <id>   remember the running images, deploy, and
#                                                             put them back if the deploy fails
#   node-run.sh rollback --run <id>                           put back the images "release" remembered
#   node-run.sh monitoring [--run <id>]                       k3s/monitoring/deploy.sh prod
#
# Why on the node: Jenkins runs as the CI role (infra/terraform/persistent/iam-ci.tf). The trainee
# permissions boundary gives roles no ssm:StartSession, so Jenkins cannot open the SSM tunnel to the
# k3s API. It may run AWS-RunShellScript on our own instance, so it ships this commit's k3s/prod and
# k3s/monitoring to the node (s3://…backup1/ci/bundles/) and runs this script there.
#
# Node mode (lib/access.sh, CITYCARE_ON_NODE=1): kubectl uses the local k3s, and every AWS call uses the
# node role (infra/terraform/prod/iam.tf): SSM parameters, ECR digests, s3://…backup1/ci/runs/.
# Secrets are read here from SSM, so none of them is ever in the Run Command text (SSM keeps it).
#
# The list of images to roll back to stays on the node in $STATE/<id>/prod-previous.txt, and a copy goes
# to s3://…backup1/ci/runs/<id>/ for the Jenkins build (reports/prod-previous.txt).
set -euo pipefail
export PATH=/snap/bin:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
export HOME=${HOME:-/root}
export CITYCARE_ON_NODE=1
cd "$(dirname "$0")"
# shellcheck source=lib/access.sh
source lib/access.sh

NS=citycare-prod
STATE=/var/lib/citycare-ci/runs
RUNS_S3="s3://${PREFIX}-s3-backup1/ci/runs"

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

ACTION=${1:-}
(($#)) && shift
TAG="" ONLY="" RUN=""
while (($#)); do
  case "$1" in
    --tag) TAG=${2:-}; shift 2 ;;
    --only) ONLY=${2:-}; shift 2 ;;
    --run) RUN=${2:-}; shift 2 ;;
    *) die "unknown option: $1" ;;
  esac
done
case "$ACTION" in
  release|rollback|monitoring) ;;
  *) die "usage: $0 release --tag <sha> --only <a,b> --run <id> | rollback --run <id> | monitoring" ;;
esac
[[ $ACTION == monitoring || $RUN =~ ^[A-Za-z0-9._-]+$ ]] || die "--run <id> is missing or not a plain name"

# Old runs and bundles are of no use after a week.
find /var/lib/citycare-ci -mindepth 2 -maxdepth 2 -mtime +7 -exec rm -rf {} + 2>/dev/null || true

if [[ $ACTION == monitoring ]]; then
  exec bash ../monitoring/deploy.sh prod
fi

mkdir -p "$STATE/$RUN"
PREVIOUS="$STATE/$RUN/prod-previous.txt"

prod_resolve
prod_kubeconfig

# The same rollback as before the move to Run Command: set the remembered images, wait for the rollouts.
rollback() {
  step "PROD rollback to the images that ran before"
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
  prod_save_images
  echo "rolled back"
}

if [[ $ACTION == rollback ]]; then
  rollback
  exit
fi

# ---------------------------------------------------------------- release
[[ $TAG =~ ^[0-9a-f]{7,40}$ ]] || die "--tag must be a commit SHA"
[[ -n $ONLY ]] || die "--only needs at least one service"

step "Remember the running images"
: > "$PREVIOUS"
IFS=, read -r -a list <<<"$ONLY"
for svc in "${list[@]}"; do
  img=$(kubectl -n "$NS" get deployment "$svc" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
  [[ -n $img ]] && echo "$svc $img" >> "$PREVIOUS"
done
if [[ -s $PREVIOUS ]]; then sed 's/^/  /' "$PREVIOUS"; else echo "  (none: first release of these services)"; fi
aws s3 cp --only-show-errors "$PREVIOUS" "$RUNS_S3/$RUN/prod-previous.txt" \
  || echo "WARNING: could not copy prod-previous.txt to $RUNS_S3/$RUN/ (the rollback here still works)" >&2

step "Deploy $TAG to PROD: $ONLY"
if ! bash ./deploy.sh --tag "$TAG" --only "$ONLY"; then
  rollback || true
  die "the PROD deploy failed; the earlier images were put back"
fi
echo "released on the node"
