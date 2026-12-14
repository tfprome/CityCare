#!/usr/bin/env bash
# PROD rebuild drill (must-have 2, BR-02.3): throw the server away, rebuild it from code, and prove
# that the app comes back with the same images and that no data is lost. Timed.
#
#   0. Create a test appointment in the PROD UI (log in as a patient and book one).
#   1. infra/scripts/prod-rebuild-drill.sh before    record the server, volume, images and the test appointment
#   2. infra/scripts/prod-rebuild-drill.sh rebuild   START; terraform destroy + apply of prod/ only; wait for the node
#   3. Jenkins: run job citycare with BUILD_ALL=true, then click "Release to PROD"
#   4. infra/scripts/prod-rebuild-drill.sh after     wait for all pods; END; compare; write summary.md
#
# Evidence goes to reports/rebuild-drill/<run id>/ (git-ignored): before.txt, rebuild.txt, after.txt and
# summary.md (PASS/FAIL per claim, START, END and the duration), ready to paste into Redmine.
#
# What is compared:
#   server replaced  the instance ID changed; the data volume ID is the same and attached to the new instance
#   app is back      all 7 Deployments and 3 StatefulSets Ready; every service runs the same ECR digest
#   data survived    the test appointment row is unchanged; the appointment count did not go down
# Only IDs, dates, times and status of the appointment are recorded, never names, emails or notes.
# The MySQL root password stays inside the pod (MYSQL_PWD from its own env), never on this machine.
#
# Needs: aws v2 + session-manager-plugin, kubectl, terraform, git. Run from a machine with the
# Terraform state access (the engineer PC). Only prod/ is destroyed: data volume, ECR, buckets and
# SSM secrets are in persistent/ and are kept.
set -euo pipefail
REPO_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=../../k3s/prod/lib/access.sh
source "$REPO_ROOT/k3s/prod/lib/access.sh"

NS=citycare-prod
APPS=(auth-service patient-service appointment-service billing-service notification-service api-gateway frontend)
STATEFULSETS=(mongo mysql rabbitmq)
PROD_TF="$REPO_ROOT/infra/terraform/prod"
PERSISTENT_TF="$REPO_ROOT/infra/terraform/persistent"
DRILL_ROOT="$REPO_ROOT/reports/rebuild-drill"
VOLUME_NAME="${PREFIX}-ebs-data-01"

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
now() { date +%s; }
stamp() { echo "$(date -u -d "@$1" '+%Y-%m-%d %H:%M:%S UTC') ($(date -d "@$1" '+%H:%M:%S %Z'))"; }
# key=value files: put <file> <key> <value>, get <file> <key>
put() { echo "$2=$3" >> "$1"; echo "  $2 = $3"; }
get() { sed -n "s/^$2=//p" "$1" | tail -n 1; }

run_dir() {
  [[ -s $DRILL_ROOT/current ]] || die "no drill started. Run: $0 before"
  echo "$DRILL_ROOT/$(cat "$DRILL_ROOT/current")"
}

connect() {
  unset INSTANCE_ID
  prod_resolve
  trap prod_close_tunnel EXIT
  prod_open_tunnel
  prod_kubeconfig
}

volume_id() {
  local id
  id=$(terraform -chdir="$PERSISTENT_TF" output -raw data_volume_id 2>/dev/null || true)
  [[ $id == vol-* ]] || id=$(aws ec2 describe-volumes --filters "Name=tag:Name,Values=$VOLUME_NAME" \
    --query 'Volumes[0].VolumeId' --output text)
  [[ $id == vol-* ]] || die "data volume $VOLUME_NAME not found"
  echo "$id"
}
volume_attached_to() {
  aws ec2 describe-volumes --volume-ids "$1" --query 'Volumes[0].Attachments[0].InstanceId' --output text
}

# Runs SQL in the PROD MySQL pod; the root password never leaves the pod.
sql() {
  kubectl -n "$NS" exec mysql-0 -c mysql -- sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -N -B hcm_appointments -e "$1"' sh "$1"
}
APPT_COLS="id, doctor_id, appointment_date, start_time, status, created_at"

# Records server, volume, images and appointments into <file>.
snapshot() {
  local f=$1 vol app img digest tag
  put "$f" instance_id "$INSTANCE_ID"
  vol=$(volume_id)
  put "$f" volume_id "$vol"
  put "$f" volume_attached_to "$(volume_attached_to "$vol")"
  put "$f" node "$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')"
  for app in "${APPS[@]}"; do
    img=$(kubectl -n "$NS" get deployment "$app" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
    digest=${img##*@}
    [[ $digest == sha256:* ]] || digest=none
    tag=none
    [[ $digest == none ]] || tag=$(aws ecr describe-images --repository-name "${PREFIX}-ecr-${app}" \
      --image-ids "imageDigest=$digest" --query 'imageDetails[0].imageTags[0]' --output text 2>/dev/null || echo none)
    put "$f" "digest_$app" "$digest"
    put "$f" "tag_$app" "$tag"
  done
  put "$f" appointments_count "$(sql 'SELECT COUNT(*) FROM appointments')"
  put "$f" appointments_max_id "$(sql 'SELECT COALESCE(MAX(id),0) FROM appointments')"
}

wait_ready() { # <timeout minutes>
  local deadline=$(( $(now) + $1 * 60 )) not_ready kind name want have
  while :; do
    not_ready=()
    for name in "${APPS[@]}" "${STATEFULSETS[@]}"; do
      kind=deployment; [[ " ${STATEFULSETS[*]} " == *" $name "* ]] && kind=statefulset
      want=$(kubectl -n "$NS" get "$kind" "$name" -o jsonpath='{.spec.replicas}' 2>/dev/null || true)
      have=$(kubectl -n "$NS" get "$kind" "$name" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
      [[ -n $want && ${have:-0} -ge $want && $want -ge 1 ]] || not_ready+=("$name")
    done
    ((${#not_ready[@]} == 0)) && return 0
    (( $(now) < deadline )) || { echo "not ready: ${not_ready[*]}" >&2; return 1; }
    echo "  waiting for: ${not_ready[*]}"
    sleep 30
  done
}

# ---------------------------------------------------------------- before
cmd_before() {
  local id dir f main_sha tag app test_id
  id=$(date -u +%Y%m%d-%H%M%S)
  dir="$DRILL_ROOT/$id"; mkdir -p "$dir"; f="$dir/before.txt"
  echo "$id" > "$DRILL_ROOT/current"
  step "Drill $id: snapshot before the rebuild"
  connect
  put "$f" time "$(now)"
  snapshot "$f"

  step "Same images after the rebuild?"
  git -C "$REPO_ROOT" fetch --quiet origin main
  main_sha=$(git -C "$REPO_ROOT" rev-parse --short=12 origin/main)
  put "$f" main_sha "$main_sha"
  for app in "${APPS[@]}"; do
    tag=$(get "$f" "tag_$app")
    [[ $tag == "$main_sha" ]] || die "$app runs $tag, but main is at $main_sha. The BUILD_ALL run would release main, not the images PROD runs now. Release main to PROD first (or wait for a quiet main), then start again."
  done
  echo "  every service runs $main_sha, the head of main: the pipeline will deploy the same ECR digests"

  step "Test appointment"
  test_id=$(get "$f" appointments_max_id)
  ((test_id > 0)) || die "there are no appointments. Book a test appointment in the PROD UI first."
  echo "  newest appointment: $APPT_COLS"
  echo "  $(sql "SELECT $APPT_COLS FROM appointments WHERE id=$test_id" | tr '\t' ' ')"
  read -r -p "Is this the test appointment you just booked? [y/N] " ok
  [[ $ok == [yY]* ]] || die "book a test appointment in the PROD UI, then run '$0 before' again"
  put "$f" test_id "$test_id"
  put "$f" test_row "$(sql "SELECT $APPT_COLS FROM appointments WHERE id=$test_id" | tr '\t' ' ')"
  echo
  echo "Next: $0 rebuild"
}

# ---------------------------------------------------------------- rebuild
cmd_rebuild() {
  local dir f start vol new key_time deadline
  dir=$(run_dir); f="$dir/rebuild.txt"
  [[ -s $dir/before.txt ]] || die "no snapshot in $dir. Run: $0 before"
  [[ ! -s $f ]] || die "this drill was already rebuilt ($f). Next: $0 after"
  command -v terraform >/dev/null || die "'terraform' is not installed"

  start=$(now)
  put "$f" start "$start"
  step "START $(stamp "$start"): terraform destroy of prod/ (answer 'yes')"
  terraform -chdir="$PROD_TF" destroy
  put "$f" destroyed "$(now)"

  step "terraform apply of prod/ (answer 'yes')"
  terraform -chdir="$PROD_TF" apply
  put "$f" applied "$(now)"

  new=$(terraform -chdir="$PROD_TF" output -raw instance_id)
  put "$f" instance_id "$new"
  vol=$(volume_id)
  put "$f" volume_attached_to "$(volume_attached_to "$vol")"

  step "Waiting for the new node (SSM agent online, kubeconfig uploaded after START)"
  deadline=$(( $(now) + 15 * 60 ))
  until [[ $(aws ssm describe-instance-information --filters "Key=InstanceIds,Values=$new" \
             --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null) == Online ]]; do
    (( $(now) < deadline )) || die "the SSM agent of $new is not online after 15 minutes: aws ec2 get-console-output --instance-id $new --latest"
    sleep 20
  done
  echo "  SSM agent online"
  until key_time=$(aws s3api head-object --bucket "${PREFIX}-s3-backup1" --key k3s/kubeconfig.yaml \
                     --query LastModified --output text 2>/dev/null) \
        && (( $(date -d "$key_time" +%s) > start )); do
    (( $(now) < deadline )) || die "the new node did not upload its kubeconfig: on the node, systemctl status citycare-kubeconfig-publish"
    sleep 20
  done
  echo "  kubeconfig uploaded $key_time"

  connect   # resolves the new instance from terraform output
  kubectl wait --for=condition=Ready node --all --timeout=600s
  put "$f" node_ready "$(now)"
  echo
  echo "Next: Jenkins job citycare -> Build with Parameters -> BUILD_ALL=true -> Release to PROD."
  echo "Then: $0 after"
}

# ---------------------------------------------------------------- after
cmd_after() {
  local dir b r f s end start dur app pass ok1 ok2 ok3 test_id row count
  dir=$(run_dir); b="$dir/before.txt"; r="$dir/rebuild.txt"; f="$dir/after.txt"; s="$dir/summary.md"
  [[ -s $r ]] || die "no rebuild recorded in $dir. Run: $0 rebuild"
  connect

  step "Waiting until every service and data store is Ready (up to 30 min)"
  wait_ready 30 || echo "WARNING: not everything is Ready; the summary shows FAIL"
  end=$(now)
  put "$f" end "$end"
  snapshot "$f"
  test_id=$(get "$b" test_id)
  row=$(sql "SELECT $APPT_COLS FROM appointments WHERE id=$test_id" | tr '\t' ' ' || true)
  put "$f" test_row "$row"

  start=$(get "$r" start)
  dur=$((end - start))
  check() { if eval "$1"; then echo PASS; else echo FAIL; fi; }

  ok1=$(check '[[ $(get "$b" instance_id) != $(get "$f" instance_id) && $(get "$b" volume_id) == $(get "$f" volume_id) && $(get "$f" volume_attached_to) == $(get "$f" instance_id) ]]')
  ok2=PASS
  wait_ready 0 >/dev/null 2>&1 || ok2=FAIL
  for app in "${APPS[@]}"; do
    [[ $(get "$b" "digest_$app") == "$(get "$f" "digest_$app")" ]] || ok2=FAIL
  done
  count=$(get "$f" appointments_count)
  ok3=$(check '[[ -n $row && $row == "$(get "$b" test_row)" && ${count:-0} -ge $(get "$b" appointments_count) ]]')

  {
    echo "### PROD rebuild drill $(cat "$DRILL_ROOT/current")"
    echo
    echo "| | |"
    echo "|---|---|"
    echo "| START (terraform destroy) | $(stamp "$start") |"
    echo "| Server rebuilt (apply done) | $(stamp "$(get "$r" applied)") |"
    echo "| Node Ready | $(stamp "$(get "$r" node_ready)") |"
    echo "| END (all pods Ready) | $(stamp "$end") |"
    echo "| **Rebuild time** | **$((dur / 60)) min $((dur % 60)) s** |"
    echo
    echo "| Claim | Before | After | Result |"
    echo "|---|---|---|---|"
    echo "| Server replaced from code | instance $(get "$b" instance_id) | instance $(get "$f" instance_id) | $ok1 |"
    echo "| Data volume reattached | $(get "$b" volume_id) on $(get "$b" volume_attached_to) | $(get "$f" volume_id) on $(get "$f" volume_attached_to) | $ok1 |"
    echo "| App back, same images | 7 services at $(get "$b" main_sha) | all Ready, same digests | $ok2 |"
    echo "| Test appointment kept | id $test_id: $(get "$b" test_row) | ${row:-missing} | $ok3 |"
    echo "| Appointment count | $(get "$b" appointments_count) | $count | $ok3 |"
    echo
    echo "Images (ECR digest, before = after):"
    echo
    for app in "${APPS[@]}"; do
      echo "- $app: \`$(get "$f" "digest_$app")\` ($( [[ $(get "$b" "digest_$app") == "$(get "$f" "digest_$app")" ]] && echo same || echo "DIFFERENT, was $(get "$b" "digest_$app")"))"
    done
  } > "$s"

  step "Summary ($s)"
  cat "$s"
  pass=true
  [[ $ok1 == PASS && $ok2 == PASS && $ok3 == PASS ]] || pass=false
  $pass || die "the drill did not pass; see $s"
  echo
  echo "Drill passed: paste $s into Redmine."
}

case "${1:-}" in
  before)  cmd_before ;;
  rebuild) cmd_rebuild ;;
  after)   cmd_after ;;
  -h|--help|"") sed -n '2,26p' "$0" ;;
  *) die "unknown step '$1' (before | rebuild | after)" ;;
esac
