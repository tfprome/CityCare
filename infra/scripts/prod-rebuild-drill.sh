#!/usr/bin/env bash
# PROD rebuild drill (must-have 2, BR-02.3): throw the server away, rebuild it from code, and prove
# that the app comes back with the same images and that no data is lost. Timed.
#
#   0. Create a test appointment in the PROD UI (log in as a patient and book one).
#   1. infra/scripts/prod-rebuild-drill.sh before    record the server, volume, images and the test
#                                                    appointment; take a fresh database backup
#   2. infra/scripts/prod-rebuild-drill.sh rebuild   check everything first; START; terraform destroy of
#                                                    prod/ only; then prod-up.sh: server, application,
#                                                    monitoring, smoke test; END
#   3. infra/scripts/prod-rebuild-drill.sh after     compare; write summary.md
#   `make rebuild-prod` runs all three. If "rebuild" fails halfway, run it again: it continues.
#
# Evidence goes to reports/rebuild-drill/<run id>/ (git-ignored): before.txt, rebuild.txt, after.txt and
# summary.md (PASS/FAIL per claim, START, END and the duration), ready to paste into Redmine.
#
# What is compared:
#   server replaced  the instance ID changed; the data volume ID is the same and attached to the new instance
#   app is back      all 7 Deployments and 3 StatefulSets Ready; every service runs the same ECR digest;
#                    the same CronJobs; monitoring Ready; the smoke test passed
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
APPS=("${PROD_APPS[@]}")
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
  put "$f" cronjobs "$(kubectl -n "$NS" get cronjobs -o jsonpath='{.items[*].metadata.name}')"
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

# Runs the backup CronJob now and waits for it.
fresh_backup() {
  local job t ok failed
  job="db-backup-rebuild-$(date +%s)"
  kubectl -n "$NS" create job --from=cronjob/db-backup "$job"
  t=$(now)
  while :; do
    ok=0 failed=0
    IFS=, read -r ok failed < <(kubectl -n "$NS" get job "$job" -o jsonpath='{.status.succeeded},{.status.failed}{"\n"}' 2>/dev/null) || true
    ((${ok:-0} >= 1)) && break
    ((${failed:-0} == 0)) || die "the backup failed: kubectl -n $NS logs job/$job --all-containers"
    (($(now) - t < 900)) || die "the backup did not finish in 15 minutes"
    sleep 5
  done
  put "$1" backup_job "$job"
}

# ---------------------------------------------------------------- before
cmd_before() {
  local id dir f test_id
  id=$(date -u +%Y%m%d-%H%M%S)
  dir="$DRILL_ROOT/$id"; mkdir -p "$dir"; f="$dir/before.txt"
  echo "$id" > "$DRILL_ROOT/current"
  step "Drill $id: snapshot before the rebuild"
  connect
  put "$f" time "$(now)"
  snapshot "$f"

  step "Images to bring back"
  prod_images > "$dir/images.txt" || die "PROD must run ECR images by digest"
  sed 's/^/  /' "$dir/images.txt"
  prod_save_images

  step "Test appointment"
  test_id=$(get "$f" appointments_max_id)
  ((test_id > 0)) || die "there are no appointments. Book a test appointment in the PROD UI first."
  echo "  newest appointment: $APPT_COLS"
  echo "  $(sql "SELECT $APPT_COLS FROM appointments WHERE id=$test_id" | tr '\t' ' ')"
  read -r -p "Is this the test appointment you just booked? [y/N] " ok
  [[ $ok == [yY]* ]] || die "book a test appointment in the PROD UI, then run '$0 before' again"
  put "$f" test_id "$test_id"
  put "$f" test_row "$(sql "SELECT $APPT_COLS FROM appointments WHERE id=$test_id" | tr '\t' ' ')"

  step "Fresh database backup (the data disk is kept; this is the safety net)"
  fresh_backup "$f"
  echo
  echo "Next: $0 rebuild"
}

# ---------------------------------------------------------------- rebuild
# Is the server still in the Terraform state?
server_exists() { grep -qx aws_instance.app <<<"$(terraform -chdir="$PROD_TF" state list 2>/dev/null)"; }

cmd_rebuild() {
  local dir b f
  dir=$(run_dir); b="$dir/before.txt"; f="$dir/rebuild.txt"
  [[ -n $(get "$b" backup_job) ]] || die "'before' did not finish in $dir. Run: $0 before"
  [[ ! -s $f || -z $(get "$f" smoke_ok) ]] || die "this drill was already rebuilt ($f). Next: $0 after"
  command -v terraform >/dev/null || die "'terraform' is not installed"
  prod_ask_smoke_login

  if [[ -s $f && -n $(get "$f" destroyed) ]]; then
    step "Continuing: the old server is already destroyed"
  else
    # Everything that could stop the rebuild is checked while the old server still runs.
    bash "$REPO_ROOT/infra/scripts/prod-up.sh" --check --images "$dir/images.txt"
    # A destroy that stopped halfway has START already and no app to test.
    if [[ ! -s $f ]]; then
      step "Smoke test of the old server (also proves that the login works)"
      unset INSTANCE_ID; prod_resolve
      SMOKE_ENV=prod-before bash "$REPO_ROOT/ci/scripts/smoke-test.sh" "http://$(prod_public_ip)" \
        || die "PROD is not healthy, or the login is wrong. Nothing was destroyed"
      put "$f" start "$(now)"
    fi
    step "START $(stamp "$(get "$f" start)"): terraform destroy of prod/ (answer 'yes'). PROD goes down"
    if ! terraform -chdir="$PROD_TF" destroy; then
      # Answered "no", or stopped before the server was touched: no drill has started.
      if server_exists; then rm -f "$f"; die "the server was not destroyed. Run '$0 rebuild' to try again"; fi
      die "the destroy did not finish. Run '$0 rebuild' again: it continues"
    fi
    put "$f" destroyed "$(now)"
  fi

  TIMES_FILE="$f" bash "$REPO_ROOT/infra/scripts/prod-up.sh" --yes --images "$dir/images.txt" \
    || die "the rebuild stopped (see above). Fix the cause, then run '$0 rebuild' again: it continues"
  echo
  echo "Next: $0 after"
}

# ---------------------------------------------------------------- after
cmd_after() {
  local dir b r f s end start dur app pass ok1 ok2 ok3 ok4 ok5 test_id row count dep
  dir=$(run_dir); b="$dir/before.txt"; r="$dir/rebuild.txt"; f="$dir/after.txt"; s="$dir/summary.md"
  [[ -s $r && -n $(get "$r" smoke_ok) ]] || die "the rebuild in $dir is not finished. Run: $0 rebuild"
  connect

  step "Is every service and data store Ready?"
  wait_ready 5 || echo "WARNING: not everything is Ready; the summary shows FAIL"
  end=$(get "$r" smoke_ok)   # END: the rebuilt PROD passed its smoke test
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
  ok4=$(check '[[ -n $(get "$b" cronjobs) && $(get "$b" cronjobs) == "$(get "$f" cronjobs)" ]]')
  ok5=PASS
  for dep in prometheus alertmanager loki alloy kube-state-metrics grafana; do
    [[ $(kubectl -n monitoring get deployment "$dep" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true) -ge 1 ]] || ok5=FAIL
  done
  count=$(get "$f" appointments_count)
  ok3=$(check '[[ -n $row && $row == "$(get "$b" test_row)" && ${count:-0} -ge $(get "$b" appointments_count) ]]')

  {
    echo "### PROD rebuild drill $(cat "$DRILL_ROOT/current")"
    echo
    echo "| | |"
    echo "|---|---|"
    echo "| START (terraform destroy) | $(stamp "$start") |"
    echo "| Old server destroyed | $(stamp "$(get "$r" destroyed)") |"
    echo "| Server rebuilt (apply done) | $(stamp "$(get "$r" applied)") |"
    echo "| Node Ready | $(stamp "$(get "$r" node_ready)") |"
    echo "| Application Ready | $(stamp "$(get "$r" app_ready)") |"
    echo "| Monitoring Ready | $(stamp "$(get "$r" monitoring_ready)") |"
    echo "| END (smoke test passed) | $(stamp "$end") |"
    echo "| **Rebuild time** | **$((dur / 60)) min $((dur % 60)) s** |"
    echo
    echo "| Claim | Before | After | Result |"
    echo "|---|---|---|---|"
    echo "| Server replaced from code | instance $(get "$b" instance_id) | instance $(get "$f" instance_id) | $ok1 |"
    echo "| Data volume reattached | $(get "$b" volume_id) on $(get "$b" volume_attached_to) | $(get "$f" volume_id) on $(get "$f" volume_attached_to) | $ok1 |"
    echo "| App back, same images | 7 services | all Ready, same digests | $ok2 |"
    echo "| Same CronJobs | $(get "$b" cronjobs) | $(get "$f" cronjobs) | $ok4 |"
    echo "| Monitoring back | | all Ready | $ok5 |"
    echo "| Works for a user | smoke test passed | smoke test passed | PASS |"
    echo "| Test appointment kept | id $test_id: $(get "$b" test_row) | ${row:-missing} | $ok3 |"
    echo "| Appointment count | $(get "$b" appointments_count) | $count | $ok3 |"
    echo
    echo "Images (ECR digest, before = after):"
    echo
    for app in "${APPS[@]}"; do
      echo "- $app (commit $(get "$f" "tag_$app")): \`$(get "$f" "digest_$app")\` ($( [[ $(get "$b" "digest_$app") == "$(get "$f" "digest_$app")" ]] && echo same || echo "DIFFERENT, was $(get "$b" "digest_$app")"))"
    done
  } > "$s"

  step "Summary ($s)"
  cat "$s"
  pass=true
  [[ "$ok1$ok2$ok3$ok4$ok5" == PASSPASSPASSPASSPASS ]] || pass=false
  $pass || die "the drill did not pass; see $s"
  echo
  echo "Drill passed: paste $s into Redmine."
}

case "${1:-}" in
  before)  cmd_before ;;
  rebuild) cmd_rebuild ;;
  after)   cmd_after ;;
  -h|--help|"") sed -n '2,31p' "$0" ;;
  *) die "unknown step '$1' (before | rebuild | after)" ;;
esac
