#!/usr/bin/env bash
# Build one image per service, tagged with the commit SHA. This is the only build: DEV and PROD
# run this exact image (must-have 4, "the same build").
#
#   ci/scripts/build.sh [<service> ...]        default: the services in reports/changed.txt
#
# Images: citycare-hcm-<service>:<sha>, the same names as `docker compose build` (with a SHA, not latest).
source "$(dirname "$0")/lib.sh"
need docker git

load_services "$@"; list=("${LIST[@]}")
((${#list[@]})) || { echo "nothing to build"; exit 0; }

export DOCKER_BUILDKIT=1   # the Dockerfiles use cache mounts
for svc in "${list[@]}"; do
  img=$(image_of "$svc")
  step "build $img"
  docker build --pull \
    --label org.opencontainers.image.revision="$(git -C "$REPO_ROOT" rev-parse HEAD)" \
    --label org.opencontainers.image.source=citycare \
    --label org.opencontainers.image.title="$svc" \
    -t "$img" "$(context_of "$svc")"
done

echo
docker image ls --format '{{.Repository}}:{{.Tag}}  {{.Size}}' | grep -F ":$SHA" || true
