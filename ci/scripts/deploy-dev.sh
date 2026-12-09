#!/usr/bin/env bash
# Roll the new images out to DEV (k3s in the Jenkins VM), or roll them back.
#
#   ci/scripts/deploy-dev.sh [<service> ...]        deploy (default: services in reports/changed.txt)
#   ci/scripts/deploy-dev.sh --rollback             put back the images that ran before the last deploy
#
# Deploy: copy each image from Docker into k3s (k3s has its own containerd), then
# `kubectl set image` on that Deployment only, and wait for the rollout. maxUnavailable 0 in the
# manifests keeps the old pod serving until the new one is Ready. If a rollout fails, every service
# changed by this run is put back at once, and the script fails.
# The images that ran before are kept in reports/dev-previous.txt, which --rollback reads
# (the Jenkinsfile calls it when the DEV smoke test fails).
#
# Needs: KUBECONFIG for DEV (Jenkins credential k3s-dev-kubeconfig), docker, and the sudoers rule
# for `k3s ctr images import -` (vagrant/provision/50-jenkins.sh). DEV must have been deployed once
# with k3s/dev/deploy.sh: this script changes images, it does not create the environment.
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

kubectl get namespace "$NS" >/dev/null 2>&1 \
  || die "namespace $NS does not exist. Deploy DEV once by hand: bash k3s/dev/deploy.sh"

if [[ ${1:-} == --rollback ]]; then
  rollback
  exit $?
fi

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
