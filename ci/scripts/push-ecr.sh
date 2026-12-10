#!/usr/bin/env bash
# Push the approved images to ECR: the same image that passed DEV, under the same SHA tag.
#
#   ci/scripts/push-ecr.sh [<service> ...]     default: the services in reports/changed.txt
#
# Runs only after the approval in Jenkins. The ECR repos are IMMUTABLE: a tag, once pushed, always
# means the same digest. A re-run of the same commit finds the tag already there and skips it.
# Writes "<service> <digest>" lines to reports/ecr-digests.txt.
#
# Needs: AWS credentials in the env (Jenkins credential aws-citycare: your own IAM access key),
# docker, aws. The ECR login password goes through a pipe, never on a command line.
source "$(dirname "$0")/lib.sh"
need aws docker

TRAINEE_ID=${TRAINEE_ID:-30256}
export AWS_REGION=${AWS_REGION:-us-east-1}
PREFIX="trainee-${TRAINEE_ID}-citycare"

load_services "$@"; list=("${LIST[@]}")
((${#list[@]})) || { echo "nothing to push"; exit 0; }

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text) \
  || die "no AWS credentials (Jenkins credential aws-citycare)"
REGISTRY="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"

step "ECR login ($REGISTRY)"
aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null
echo "logged in"

digest_of() {
  aws ecr describe-images --repository-name "$1" --image-ids "imageTag=$SHA" \
    --query 'imageDetails[0].imageDigest' --output text 2>/dev/null || true
}

: > "$REPORTS/ecr-digests.txt"
for svc in "${list[@]}"; do
  repo="${PREFIX}-ecr-${svc}"
  local_img=$(image_of "$svc")
  remote="${REGISTRY}/${repo}:${SHA}"
  step "$svc -> $remote"
  digest=$(digest_of "$repo")
  if [[ $digest == sha256:* ]]; then
    echo "already in ECR: $digest (immutable tag, not pushed again)"
  else
    docker image inspect "$local_img" >/dev/null 2>&1 || die "image $local_img is not in Docker (run ci/scripts/build.sh)"
    docker tag "$local_img" "$remote"
    docker push --quiet "$remote"
    digest=$(digest_of "$repo")
    [[ $digest == sha256:* ]] || die "pushed $remote but ECR shows no digest for it"
    docker rmi "$remote" >/dev/null   # the local name stays as citycare-hcm-<svc>:<sha>
  fi
  echo "$svc $digest" >> "$REPORTS/ecr-digests.txt"
done

docker logout "$REGISTRY" >/dev/null 2>&1 || true
echo
cat "$REPORTS/ecr-digests.txt"
