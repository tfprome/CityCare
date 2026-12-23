#!/usr/bin/env bash
# Bring PROD up completely: the server (Terraform prod/), the application, monitoring, and a smoke test.
#
#   infra/scripts/prod-up.sh                  check, terraform apply, wait for the node, deploy, smoke test
#   infra/scripts/prod-up.sh --check          only the checks; changes nothing
#   infra/scripts/prod-up.sh --images <file>  deploy these images instead of the list saved in S3
#   infra/scripts/prod-up.sh --yes            no questions, terraform apply -auto-approve (used by the rebuild
#                                             drill, after its own checks and Terraform's destroy question)
#
# The images are the ones PROD ran last (prod_save_images in k3s/prod/lib/access.sh), by digest: tested and
# approved already, so nothing is built and Jenkins is not needed. Safe to run again after a failure: every
# step continues from what is there. It never destroys anything itself, but read Terraform's plan before "yes".
# The database disk, ECR, buckets and SSM secrets are in persistent/ and are not touched.
#
# Needs: aws v2 + session-manager-plugin, kubectl, terraform, git, curl, on the engineer PC.
# Env: SMOKE_USER, SMOKE_PASSWORD (asked for when missing, never stored);
#      TIMES_FILE: append "<step>=<epoch>" lines to this file (the rebuild drill's evidence).
set -euo pipefail
REPO_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=../../k3s/prod/lib/access.sh
source "$REPO_ROOT/k3s/prod/lib/access.sh"

PROD_TF="$REPO_ROOT/infra/terraform/prod"
CHECK="" YES="" IMAGES=""
step() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
mark() { if [[ -n ${TIMES_FILE:-} ]]; then echo "$1=$(date +%s)" >> "$TIMES_FILE"; fi; }
while (($#)); do
  case "$1" in
    --check) CHECK=1; shift ;;
    --yes) YES=1; shift ;;
    --images) IMAGES=${2:-}; [[ -r $IMAGES ]] || die "--images: cannot read '$IMAGES'"; shift 2 ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

WORK=$(mktemp -d)
trap 'prod_close_tunnel; rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------- 1. checks, before anything changes
step "Checks"
for tool in aws session-manager-plugin kubectl terraform git curl; do
  command -v "$tool" >/dev/null || die "'$tool' is not installed"
done
aws sts get-caller-identity >/dev/null 2>&1 || die "no AWS credentials"
echo "ok    tools and AWS login"

if [[ -n $IMAGES ]]; then
  cp "$IMAGES" "$WORK/images.txt"
else
  aws s3 cp --only-show-errors "$PROD_IMAGES_S3_URI" "$WORK/images.txt" \
    || die "no image list in $PROD_IMAGES_S3_URI. Every deploy writes it; or give one with --images"
fi
problems=0
for app in "${PROD_APPS[@]}"; do
  digest=$(awk -v a="$app" '$1 == a { print $2 }' "$WORK/images.txt")
  if [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] && aws ecr describe-images --repository-name "${PREFIX}-ecr-${app}" \
       --image-ids "imageDigest=$digest" >/dev/null 2>&1; then
    echo "ok    $app $digest is in ECR"
  else
    echo "FAIL  $app: '${digest:-not in the list}' is not in ECR" >&2; problems=1
  fi
done

# The parameter names that deploy.sh and the monitoring deploy read. Names only, never values.
have=$(aws ssm describe-parameters --parameter-filters "Key=Name,Option=BeginsWith,Values=/trainee-${TRAINEE_ID}/citycare/" \
  --query 'Parameters[].Name' --output text | tr '\t' '\n' | sed 's#.*/##') || die "could not list the SSM parameters"
missing=0
for n in $(sed -n '/^names=(/,/)$/p' "$REPO_ROOT/k3s/prod/deploy.sh" | tr -d '()' | sed 's/^names=//') grafana-admin-password; do
  grep -qx -- "$n" <<<"$have" || { echo "FAIL  SSM parameter $n is missing (infra/scripts/prod-secrets.sh)" >&2; missing=1; }
done
((missing)) && problems=1 || echo "ok    secrets are in SSM"
((problems == 0)) || die "PROD could not be deployed like this. Nothing was changed"

# The manifests come from this folder: they should be the ones PROD ran.
commit=$(awk '$1 == "commit" { print $2 }' "$WORK/images.txt")
note=""
if [[ -z $commit || $commit == unknown ]] || ! git -C "$REPO_ROOT" cat-file -e "$commit^{commit}" 2>/dev/null; then
  note="It is not known here which commit's manifests PROD ran (${commit:-unknown})."
elif ! git -C "$REPO_ROOT" diff --quiet "$commit" -- k3s/prod k3s/monitoring ':!*.md'; then
  note="These files differ from commit $commit, which PROD ran:
$(git -C "$REPO_ROOT" diff --stat "$commit" -- k3s/prod k3s/monitoring ':!*.md')"
fi
if [[ -z $note ]]; then
  echo "ok    k3s/ is the same as in commit $commit"
else
  printf 'NOTE  %s\nThe manifests in this folder will be deployed.\n' "$note"
  if [[ -z $YES ]]; then
    read -r -p "Go on with these? [y/N] " answer || true
    [[ ${answer:-} == [yY]* ]] || die "stopped. Nothing was changed"
  fi
fi
[[ -z $CHECK ]] || { echo; echo "Checks passed. Nothing was changed."; exit 0; }
prod_ask_smoke_login

# ---------------------------------------------------------------- 2. server
step "Server: terraform apply of prod/"
terraform -chdir="$PROD_TF" apply ${YES:+-auto-approve}
mark applied

unset INSTANCE_ID
prod_resolve
step "Waiting for the node (SSM agent, kubeconfig, k3s)"
deadline=$(($(date +%s) + 15 * 60))
until [[ $(aws ssm describe-instance-information --filters "Key=InstanceIds,Values=$INSTANCE_ID" \
           --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null) == Online ]]; do
  (($(date +%s) < deadline)) || die "the SSM agent of $INSTANCE_ID is not online after 15 minutes: aws ec2 get-console-output --instance-id $INSTANCE_ID --latest"
  sleep 10
done
echo "SSM agent online"
# The node uploads its kubeconfig at every boot: one from before this boot belongs to an older server.
booted=$(date -d "$(aws ec2 describe-instances --instance-ids "$INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].LaunchTime' --output text)" +%s)
until t=$(aws s3api head-object --bucket "${PREFIX}-s3-backup1" --key k3s/kubeconfig.yaml \
            --query LastModified --output text 2>/dev/null) && (($(date -d "$t" +%s) > booted)); do
  (($(date +%s) < deadline)) || die "the node did not upload its kubeconfig: on the node, systemctl status citycare-kubeconfig-publish"
  sleep 10
done
echo "kubeconfig uploaded $t"
prod_open_tunnel
prod_kubeconfig
kubectl wait --for=condition=Ready node --all --timeout=600s
mark node_ready

# ---------------------------------------------------------------- 3. application and monitoring
step "Application"
# A new node downloads every image at once, which can outlast a rollout timeout. deploy.sh is safe to
# repeat, and the second time the images are there.
bash "$REPO_ROOT/k3s/prod/deploy.sh" --images "$WORK/images.txt" || {
  step "The first try did not finish: once more"
  bash "$REPO_ROOT/k3s/prod/deploy.sh" --images "$WORK/images.txt" \
    || die "the application is not up (see above). Fix the cause, then run this script again"
}
mark app_ready

step "Monitoring"
bash "$REPO_ROOT/k3s/monitoring/deploy.sh" prod || die "monitoring is not up; the application is. Fix the cause, then run this script again"
mark monitoring_ready

# ---------------------------------------------------------------- 4. smoke test
step "Smoke test"
ip=$(prod_public_ip)
SMOKE_ENV=prod bash "$REPO_ROOT/ci/scripts/smoke-test.sh" "http://$ip" \
  || die "PROD is deployed but the smoke test failed (reports/smoke-prod.txt)"
mark smoke_ok
step "PROD is up: http://$ip (server, application and monitoring)"
