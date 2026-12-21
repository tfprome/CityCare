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

# ---------------------------------------------------------------- AWS: the CI role
# The Jenkins credential aws-citycare holds the key of the IAM user trainee-<id>-citycare-user-ci. Its
# only right is to assume trainee-<id>-citycare-role-ci (infra/terraform/persistent/iam-ci.tf), and every
# AWS call of the pipeline runs as that role: ECR push and pull, SSM Run Command on the PROD node, the
# ci/ prefix of the backup bucket. No SSM parameters, no other bucket, no IAM.
#
# aws_ci_role swaps the credentials in the env (or the default profile, by hand) for the role's
# temporary keys (1 hour). It logs the key's owner ("AWS key of") and the role session ("AWS as") as
# evidence. Returns 1 when there are no AWS credentials at all.
# In Jenkins (JENKINS_URL set) the key must belong to the CI user, and a failed assume stops the build.
# By hand the role refuses you (it trusts only the CI user), so it warns and goes on with your own
# credentials. CI_ROLE=off skips it (by hand only).
CI_ROLE_NAME="trainee-${TRAINEE_ID}-citycare-role-ci"
CI_USER_NAME="trainee-${TRAINEE_ID}-citycare-user-ci"
aws_ci_role() {
  command -v aws >/dev/null || return 1
  if [[ -n ${AWS_SESSION_TOKEN:-} || ${CI_ROLE:-on} == off ]]; then
    aws sts get-caller-identity >/dev/null 2>&1   # already a role session, or skipped on purpose
    return
  fi
  local account caller session creds
  read -r account caller < <(aws sts get-caller-identity --query '[Account,Arn]' --output text 2>/dev/null) || true
  [[ -n ${account:-} && -n ${caller:-} ]] || return 1
  echo "AWS key of: $caller"
  if [[ -n ${JENKINS_URL:-} && $caller != "arn:aws:iam::${account}:user/${CI_USER_NAME}" ]]; then
    die "the Jenkins credential aws-citycare is not the key of ${CI_USER_NAME} (it is $caller). Put the CI user's key in vagrant/.env (CITYCARE_AWS_ACCESS_KEY_ID/SECRET), then: vagrant provision --provision-with jenkins"
  fi
  # Session names allow letters, digits and +=,.@- only, at most 64 characters.
  # Jenkins' BUILD_TAG is jenkins-<job>-<build number>.
  session=$(printf '%s' "${BUILD_TAG:-manual-$(id -un)}" | tr -c 'A-Za-z0-9+=,.@-' '-' | cut -c1-64)
  if ! creds=$(aws sts assume-role --role-arn "arn:aws:iam::${account}:role/${CI_ROLE_NAME}" \
                 --role-session-name "$session" --duration-seconds 3600 \
                 --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text); then
    [[ -z ${JENKINS_URL:-} ]] \
      || die "could not assume $CI_ROLE_NAME as ${CI_USER_NAME}: check the role's trust (infra/terraform/persistent/iam-ci.tf)"
    echo "WARNING: could not assume $CI_ROLE_NAME (it trusts only ${CI_USER_NAME}); going on with your own AWS credentials" >&2
    return 0
  fi
  read -r AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN <<<"$creds"
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
  unset creds AWS_PROFILE
  echo "AWS as $(aws sts get-caller-identity --query Arn --output text)"
}

# Sets ACCOUNT_ID and REGISTRY and logs Docker in to ECR (the password goes through a pipe), as the CI role.
# Returns 1, without a message, when aws or AWS credentials are missing.
ecr_login() {
  command -v aws >/dev/null || return 1
  aws_ci_role || return 1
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

# ---------------------------------------------------------------- PROD through SSM Run Command
# The CI role may not open SSM sessions (trainee permissions boundary), so Jenkins never talks to the
# PROD k3s API. It runs k3s/prod/node-run.sh ON the node instead (AWS-RunShellScript), see prod_on_node.
CI_BUCKET="trainee-${TRAINEE_ID}-citycare-s3-backup1"
CI_S3="s3://${CI_BUCKET}/ci"

# Sets INSTANCE_ID and PROD_IP of the PROD node, found by its Name tag (the naming rule, as in
# k3s/prod/lib/access.sh). Stops when there is not exactly one, or when it is not running.
ci_prod_instance() {
  local out n state
  out=$(aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=trainee-${TRAINEE_ID}-citycare-ec2-app-01" \
              "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[].[InstanceId,State.Name,PublicIpAddress]' --output text) \
    || die "could not list the PROD instance (see the AWS error above)"
  n=$(grep -c . <<<"$out" || true)
  ((n == 1)) || die "expected 1 instance named trainee-${TRAINEE_ID}-citycare-ec2-app-01, found $n. Is PROD applied?"
  read -r INSTANCE_ID state PROD_IP <<<"$out"
  [[ $state == running ]] \
    || die "the PROD instance $INSTANCE_ID is '$state' (it runs on weekdays 09:00-19:00 Asia/Dhaka, see infra/terraform/prod/schedule.tf)"
  echo "PROD node $INSTANCE_ID ($state), http://$PROD_IP"
}

# A name for this run: the bundle, the command output and the rollback list are filed under it.
ci_run_id() { printf '%s-%s-%s' "$(date -u +%Y%m%dT%H%M%SZ)" "$SHA" "${BUILD_NUMBER:-manual}"; }

# prod_on_node <node-run.sh arguments...>  (needs INSTANCE_ID and CI_RUN)
# 1. Uploads this commit's k3s/prod and k3s/monitoring (git archive: committed files only) once per run.
# 2. Sends AWS-RunShellScript to the node: download and unpack the bundle, run k3s/prod/node-run.sh.
#    Nothing secret is in the command (SSM keeps its text): the node reads the secrets from SSM itself.
# 3. Waits for it, prints the node's stdout and stderr (from S3, so nothing is cut off; a copy stays in
#    reports/prod-node/), and returns its exit code.
prod_on_node() {
  local bundle="$CI_S3/bundles/$CI_RUN.tar.gz" dir="/var/lib/citycare-ci/bundles/$CI_RUN"
  if [[ ${CI_BUNDLE_SENT:-} != "$CI_RUN" ]]; then
    git -C "$REPO_ROOT" archive --format=tar.gz HEAD k3s/prod k3s/monitoring \
      | aws s3 cp --only-show-errors - "$bundle" || die "could not upload the deploy bundle to $bundle"
    CI_BUNDLE_SENT=$CI_RUN
  fi

  # AWS-RunShellScript runs these lines with sh. No double quotes or backslashes in them (they go
  # into JSON as they are); the arguments are service names, SHAs and run IDs only.
  local lines=(
    "set -e"
    "export PATH=/snap/bin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/root AWS_REGION=$AWS_REGION TRAINEE_ID=$TRAINEE_ID"
    "rm -rf $dir && mkdir -p $dir"
    "aws s3 cp --only-show-errors $bundle $dir/bundle.tar.gz"
    "tar -xzf $dir/bundle.tar.gz -C $dir"
    "exec bash $dir/k3s/prod/node-run.sh $*"
  )
  local params line sep=""
  params=$(mktemp)
  {
    printf '{"executionTimeout":["3600"],"commands":['
    for line in "${lines[@]}"; do
      [[ $line != *[\\\"]* ]] || die "prod_on_node: a command line holds a quote or backslash: $line"
      printf '%s"%s"' "$sep" "$line"; sep=","
    done
    printf ']}'
  } > "$params"

  local cmd_id
  cmd_id=$(aws ssm send-command --instance-ids "$INSTANCE_ID" --document-name AWS-RunShellScript \
    --comment "citycare $SHA: node-run.sh $1" --timeout-seconds 600 \
    --parameters "file://$params" \
    --output-s3-bucket-name "$CI_BUCKET" --output-s3-key-prefix "ci/output/$CI_RUN" \
    --query Command.CommandId --output text) || { rm -f "$params"; die "ssm send-command failed (see the AWS error above)"; }
  rm -f "$params"
  echo "Run Command $cmd_id on $INSTANCE_ID: node-run.sh $*"

  local status waited=0
  while :; do
    sleep 10; waited=$((waited + 10))
    # Right after send-command the invocation may not exist yet: count that as Pending.
    status=$(aws ssm get-command-invocation --command-id "$cmd_id" --instance-id "$INSTANCE_ID" \
               --query Status --output text 2>/dev/null) || status=Pending
    case $status in
      Pending|InProgress|Delayed) ((waited % 60)) || echo "  ... $status after ${waited}s" ;;
      *) break ;;
    esac
    ((waited < 4200)) || { status=TimedOut; break; }
  done

  local code out="$REPORTS/prod-node/$CI_RUN-$1"
  code=$(aws ssm get-command-invocation --command-id "$cmd_id" --instance-id "$INSTANCE_ID" \
           --query ResponseCode --output text 2>/dev/null || echo -1)
  mkdir -p "$out"
  aws s3 cp --only-show-errors --recursive "$CI_S3/output/$CI_RUN/$cmd_id/" "$out/" \
    || echo "WARNING: no command output in $CI_S3/output/$CI_RUN/$cmd_id/" >&2
  step "Node output ($1): $status, exit code $code"
  if find "$out" -type f -name stdout | grep -q .; then
    find "$out" -type f -name stdout -exec cat {} + 2>/dev/null || true
    if find "$out" -type f -name stderr -size +0 | grep -q .; then
      echo "---- stderr"
      find "$out" -type f -name stderr -exec cat {} + 2>/dev/null || true
    fi
  else
    # No output file in S3 (the agent could not write it): SSM keeps the first 24,000 characters itself.
    echo "(from SSM, may be cut off at 24,000 characters)"
    aws ssm get-command-invocation --command-id "$cmd_id" --instance-id "$INSTANCE_ID" \
      --query '[StandardOutputContent,StandardErrorContent]' --output text 2>/dev/null | tee "$out/ssm-output.txt" || true
  fi
  [[ $status == Success ]]
}
