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
#   full    when DEV does not exist, is incomplete (an app Deployment is missing), or
#           reports/dev-full.txt asks for it (k3s/dev/** changed, first build: see changed-services.sh).
#           Deletes DEV (k3s/dev/destroy.sh -y: namespace, pods, secrets, DEV data), then runs
#           k3s/dev/deploy.sh with IMAGE_TAG=$SHA: new namespace and secrets, databases, every manifest,
#           and waits for every rollout. Needs all 7 images at $SHA (checked before deleting anything).
#           There is nothing to roll back to after a full deploy; the next build tries again.
# If a rollout fails, the images that ran before (reports/dev-previous.txt) are put back and the
# script fails. --rollback reads the same file (the Jenkinsfile calls it when the DEV smoke test fails).
#
# Needs: KUBECONFIG for DEV (Jenkins credential k3s-dev-kubeconfig), docker, openssl, and the sudoers
# rule for `k3s ctr images import -` (vagrant/provision/50-jenkins.sh).
source "$(dirname "$0")/lib.sh"
need kubectl docker

NS=$DEV_NS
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
full_reason=$(dev_full_reason)
[[ -n $full_reason || ! -s $REPORTS/dev-full.txt ]] || full_reason=$(<"$REPORTS/dev-full.txt")

if [[ -n $full_reason ]]; then
  step "Full DEV deploy ($full_reason) with images tagged $SHA"
  # Check first: never delete DEV without everything needed to deploy it again.
  missing=()
  for svc in "${APPS[@]}"; do
    docker image inspect "$(image_of "$svc")" >/dev/null 2>&1 || missing+=("$svc")
  done
  ((${#missing[@]} == 0)) \
    || die "a full DEV deploy needs all 7 images at $SHA; missing: ${missing[*]}. Run the build with BUILD_ALL=true"

  : > "$PREVIOUS"   # DEV is replaced, so a smoke-test rollback has nothing to put back
  step "Deleting the old DEV (namespace $NS)"
  bash "$REPO_ROOT/k3s/dev/destroy.sh" -y
  step "Deploying DEV from scratch"
  IMAGE_PREFIX="$IMAGE_PREFIX" IMAGE_TAG="$SHA" bash "$REPO_ROOT/k3s/dev/deploy.sh" \
    || die "the full DEV deploy failed (see above). Look at: kubectl -n $NS get pods; the next build deploys DEV again"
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
  before=$(current_image "$svc") || die "deployment $svc is missing in $NS. Run the build again (it will redeploy DEV) or with BUILD_ALL=true"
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
