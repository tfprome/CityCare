#!/usr/bin/env bash
# Roll the new images out to DEV (k3s in the Jenkins VM), or roll them back.
#
#   ci/scripts/deploy-dev.sh [<service> ...]        deploy (default: services in reports/changed.txt)
#   ci/scripts/deploy-dev.sh --rollback             put back the images that ran before the last deploy
#
# Two modes:
#   images  (normal) copy each new image from Docker into k3s (k3s has its own containerd), then
#           `kubectl set image` on that Deployment only, and wait for the rollout. maxUnavailable 0
#           in the manifests keeps the old pod serving until the new one is Ready.
#   full    when DEV does not exist yet (namespace missing) or reports/dev-full.txt says so
#           (k3s/dev/** changed, see changed-services.sh): run k3s/dev/deploy.sh with IMAGE_TAG=$SHA.
#           It creates the namespace and secrets, starts the databases, applies every manifest and
#           waits for every rollout. Needs all 7 images at $SHA (changed-services.sh lists all 7).
# If a rollout fails, the images that ran before (reports/dev-previous.txt) are put back and the
# script fails. --rollback reads the same file (the Jenkinsfile calls it when the DEV smoke test fails).
#
# Needs: KUBECONFIG for DEV (Jenkins credential k3s-dev-kubeconfig), docker, openssl, and the sudoers
# rule for `k3s ctr images import -` (vagrant/provision/50-jenkins.sh).
source "$(dirname "$0")/lib.sh"
need kubectl docker

NS=citycare-dev
PREVIOUS="$REPORTS/dev-previous.txt"

current_image() { kubectl -n "$NS" get deployment "$1" -o jsonpath='{.spec.template.spec.containers[0].image}'; }

# Reads "<service> <image>" lines and sets those images, then waits for every rollout.
set_images() {
  local failed=() svc img
  while read -r svc img; do
    kubectl -n "$NS" set image "deployment/$svc" "$svc=$img"
  done
  for svc in $(cut -d' ' -f1 "$1"); do
    kubectl -n "$NS" rollout status "deployment/$svc" --timeout=300s || failed+=("$svc")
  done
  ((${#failed[@]} == 0)) || { echo "not ready: ${failed[*]}" >&2; return 1; }
}

rollback() {
  [[ -s $PREVIOUS ]] || { echo "nothing to roll back"; return 0; }
  step "DEV rollback to the images that ran before"
  sed 's/^/  /' "$PREVIOUS"
  set_images "$PREVIOUS" < "$PREVIOUS"
}

if [[ ${1:-} == --rollback ]]; then
  kubectl get namespace "$NS" >/dev/null 2>&1 || { echo "namespace $NS does not exist: nothing to roll back"; exit 0; }
  rollback
  exit $?
fi

# ---------------------------------------------------------------- full mode
full_reason=""
if ! kubectl get namespace "$NS" >/dev/null 2>&1; then
  kubectl get --raw /readyz >/dev/null 2>&1 || die "kubectl cannot reach the DEV cluster (KUBECONFIG)"
  full_reason="namespace $NS does not exist yet"
elif [[ -s $REPORTS/dev-full.txt ]]; then
  full_reason=$(<"$REPORTS/dev-full.txt")
fi

if [[ -n $full_reason ]]; then
  step "Full DEV apply ($full_reason) with images tagged $SHA"
  missing=()
  for svc in "${APPS[@]}"; do
    docker image inspect "$(image_of "$svc")" >/dev/null 2>&1 || missing+=("$svc")
  done
  ((${#missing[@]} == 0)) \
    || die "a full DEV apply needs all 7 images at $SHA; missing: ${missing[*]}. Run the build with BUILD_ALL=true"

  # Remember what runs now (if DEV exists), so a failure can put it back.
  : > "$PREVIOUS"
  if kubectl get namespace "$NS" >/dev/null 2>&1; then
    for svc in "${APPS[@]}"; do
      before=$(current_image "$svc" 2>/dev/null) && echo "$svc $before" >> "$PREVIOUS"
    done
  fi

  if ! IMAGE_PREFIX="$IMAGE_PREFIX" IMAGE_TAG="$SHA" bash "$REPO_ROOT/k3s/dev/deploy.sh"; then
    rollback || true
    die "the full DEV apply failed (see above). Look at: kubectl -n $NS get pods"
  fi
  exit 0
fi

# ---------------------------------------------------------------- images mode

load_services "$@"; list=("${LIST[@]}")
((${#list[@]})) || { echo "nothing to deploy"; exit 0; }

# Remember what runs now, so a failure can put it back.
: > "$PREVIOUS"
NEW="$REPORTS/dev-new.txt"
: > "$NEW"
for svc in "${list[@]}"; do
  before=$(current_image "$svc") || die "deployment $svc is missing in $NS (run k3s/dev/deploy.sh once)"
  img=$(image_of "$svc")
  if [[ $before == "$img" || $before == "docker.io/library/$img" ]]; then
    echo "same    $svc already runs $img"
    continue
  fi
  echo "$svc $before" >> "$PREVIOUS"
  echo "$svc $img" >> "$NEW"
done
[[ -s $NEW ]] || { echo "DEV already runs these images"; exit 0; }

step "Copy images into k3s"
for img in $(cut -d' ' -f2 "$NEW"); do
  docker image inspect "$img" >/dev/null 2>&1 || die "image $img is not in Docker (run ci/scripts/build.sh)"
  echo "import  $img"
  docker save "$img" | sudo -n k3s ctr images import - >/dev/null
done

step "Roll out to $NS"
if ! set_images "$NEW" < "$NEW"; then
  rollback || true
  die "the DEV rollout failed and was rolled back. Look at: kubectl -n $NS describe pod -l app.kubernetes.io/name=<service>"
fi
kubectl -n "$NS" get deploy -o custom-columns=SERVICE:.metadata.name,IMAGE:.spec.template.spec.containers[0].image,READY:.status.readyReplicas
