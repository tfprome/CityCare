#!/usr/bin/env bash
# Push the approved images to ECR: the same image that passed DEV, under the same SHA tag.
#
#   ci/scripts/push-ecr.sh [<service> ...]     default: the services in reports/changed.txt
#
# Runs only after the approval in Jenkins. The ECR repos are IMMUTABLE: a tag, once pushed, always
# means the same digest. A re-run of the same commit finds the tag already there and skips it.
# Writes "<service> <digest>" lines to reports/ecr-digests.txt.
#
# Needs: AWS credentials in the env (Jenkins credential aws-citycare, the CI user's key; ecr_login
# assumes the CI role first), docker, aws. The ECR login password goes through a pipe, never on a
# command line.
source "$(dirname "$0")/lib.sh"
need aws docker

load_services "$@"; list=("${LIST[@]}")
((${#list[@]})) || { echo "nothing to push"; exit 0; }

step "ECR login"
ecr_login || die "no AWS credentials (Jenkins credential aws-citycare)"
echo "logged in to $REGISTRY"

: > "$REPORTS/ecr-digests.txt"
for svc in "${list[@]}"; do
  repo=$(ecr_repo_of "$svc")
  local_img=$(image_of "$svc")
  remote="${REGISTRY}/${repo}:${SHA}"
  step "$svc -> $remote"
  digest=$(ecr_digest_of "$svc")
  if [[ $digest == sha256:* ]]; then
    echo "already in ECR: $digest (immutable tag, not pushed again)"
  else
    docker image inspect "$local_img" >/dev/null 2>&1 || die "image $local_img is not in Docker (run ci/scripts/build.sh)"
    docker tag "$local_img" "$remote"
    docker push --quiet "$remote"
    digest=$(ecr_digest_of "$svc")
    [[ $digest == sha256:* ]] || die "pushed $remote but ECR shows no digest for it"
    docker rmi "$remote" >/dev/null   # the local name stays as citycare-hcm-<svc>:<sha>
  fi
  echo "$svc $digest" >> "$REPORTS/ecr-digests.txt"
done

docker logout "$REGISTRY" >/dev/null 2>&1 || true
echo
cat "$REPORTS/ecr-digests.txt"
