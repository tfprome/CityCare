# shellcheck shell=bash
# Shared settings for ci/scripts/*.sh. Sourced, never run.
#
# Every script works the same in Jenkins and by hand from the repo root, for example:
#   ci/scripts/build.sh auth-service
# Services come from the arguments, or from reports/changed.txt (written by changed-services.sh).

set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
REPORTS="$REPO_ROOT/reports"
mkdir -p "$REPORTS"

# The same 7 services as k3s/dev/deploy.sh and k3s/prod/deploy.sh, and the same image names as docker compose.
APPS=(auth-service patient-service appointment-service billing-service notification-service api-gateway frontend)
IMAGE_PREFIX=citycare-hcm-

# The image tag: the commit SHA, 12 characters (k3s/prod/deploy.sh accepts 7-40 hex characters).
SHA=${SHA:-$(git -C "$REPO_ROOT" rev-parse --short=12 HEAD)}

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need() { for t in "$@"; do command -v "$t" >/dev/null || die "'$t' is not installed on this machine"; done; }

# Build context of a service, as in docker-compose.yml.
context_of() {
  case "$1" in
    frontend) echo "$REPO_ROOT/frontend" ;;
    *) echo "$REPO_ROOT/services/$1" ;;
  esac
}

image_of() { echo "${IMAGE_PREFIX}$1:$SHA"; }

# ECR, the PROD registry. Tags are immutable there, so <repo>:<sha> always means one digest.
TRAINEE_ID=${TRAINEE_ID:-30256}
export AWS_REGION=${AWS_REGION:-us-east-1}
ecr_repo_of() { echo "trainee-${TRAINEE_ID}-citycare-ecr-$1"; }

# Digest of <service>:$SHA in ECR, or nothing when that tag is not there.
ecr_digest_of() {
  aws ecr describe-images --repository-name "$(ecr_repo_of "$1")" --image-ids "imageTag=$SHA" \
    --query 'imageDetails[0].imageDigest' --output text 2>/dev/null || true
}

# Sets ACCOUNT_ID and REGISTRY and logs Docker in to ECR (the password goes through a pipe).
# Returns 1, without a message, when aws or AWS credentials are missing.
ecr_login() {
  command -v aws >/dev/null || return 1
  ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text 2>/dev/null) || return 1
  REGISTRY="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
  aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null
}

DEV_NS=citycare-dev

# Prints why DEV needs a full deploy (delete DEV, then k3s/dev/deploy.sh), or nothing when DEV is
# complete. Needs kubectl and KUBECONFIG for DEV; stops the script if the cluster cannot be reached.
dev_full_reason() {
  kubectl get --raw /readyz >/dev/null 2>&1 || die "kubectl cannot reach the DEV cluster (KUBECONFIG)"
  kubectl get namespace "$DEV_NS" >/dev/null 2>&1 || { echo "DEV namespace $DEV_NS does not exist yet"; return 0; }
  local have a missing=()
  have=$(kubectl -n "$DEV_NS" get deployments -o name)
  for a in "${APPS[@]}"; do grep -qx "deployment.apps/$a" <<<"$have" || missing+=("$a"); done
  ((${#missing[@]} == 0)) || echo "DEV is incomplete (missing: ${missing[*]})"
}

# Sets the array LIST to the services to work on: the arguments if any, else reports/changed.txt.
# Runs in the calling shell (not a subshell), so a bad name really stops the script.
load_services() {
  LIST=("$@")
  if ((${#LIST[@]} == 0)); then
    [[ -f $REPORTS/changed.txt ]] || die "no services given and no reports/changed.txt (run changed-services.sh first)"
    mapfile -t LIST < "$REPORTS/changed.txt"
  fi
  local s
  for s in "${LIST[@]}"; do
    [[ " ${APPS[*]} " == *" $s "* ]] || die "'$s' is not one of: ${APPS[*]}"
  done
}
