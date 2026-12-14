#!/usr/bin/env bash
# Build one image per service, tagged with the commit SHA. This is the only build: DEV and PROD
# run this exact image (must-have 4, "the same build").
#
#   ci/scripts/build.sh [<service> ...]        default: the services in reports/changed.txt
#
# Images: citycare-hcm-<service>:<sha>, the same names as `docker compose build` (with a SHA, not latest).
#
# A SHA that is already in ECR is pulled from there (by digest), not built again. That happens when
# an environment is rebuilt: a new DEV VM (vagrant destroy/up), or a BUILD_ALL run after a PROD
# rebuild. A second `docker build` of the same commit gives different bytes (newer base image), so
# DEV would no longer run what PROD runs. Pulling keeps both on the one image ECR holds for the SHA.
# Without AWS credentials (no Jenkins credential aws-citycare) every image is built, with a warning.
# REUSE_ECR=false forces a fresh build of everything.
source "$(dirname "$0")/lib.sh"
need docker git

load_services "$@"; list=("${LIST[@]}")
((${#list[@]})) || { echo "nothing to build"; exit 0; }

REUSE=false
if [[ ${REUSE_ECR:-true} == true ]]; then
  if ecr_login; then
    REUSE=true
    trap 'docker logout "$REGISTRY" >/dev/null 2>&1 || true' EXIT
  else
    echo "WARNING: no AWS credentials, so ECR is not checked and every image is built here. If this SHA"
    echo "         is already in ECR, DEV will run a different build of it than PROD."
  fi
fi

export DOCKER_BUILDKIT=1   # the Dockerfiles use cache mounts
for svc in "${list[@]}"; do
  img=$(image_of "$svc")
  if $REUSE; then
    digest=$(ecr_digest_of "$svc")
    if [[ $digest == sha256:* ]]; then
      remote="${REGISTRY}/$(ecr_repo_of "$svc")@${digest}"
      step "reuse $img from ECR ($digest)"
      docker pull --quiet "$remote" >/dev/null
      docker tag "$remote" "$img"
      docker rmi "$remote" >/dev/null 2>&1 || true   # the local name stays as citycare-hcm-<svc>:<sha>
      continue
    fi
  fi
  step "build $img"
  docker build --pull \
    --label org.opencontainers.image.revision="$(git -C "$REPO_ROOT" rev-parse HEAD)" \
    --label org.opencontainers.image.source=citycare \
    --label org.opencontainers.image.title="$svc" \
    -t "$img" "$(context_of "$svc")"
done

echo
docker image ls --format '{{.Repository}}:{{.Tag}}  {{.Size}}' | grep -F ":$SHA" || true
