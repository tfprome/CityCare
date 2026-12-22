#!/usr/bin/env bash
# NetworkPolicy, securityContext and ServiceAccount check of PROD (#661120, WBS 4.2.2): the blocked-traffic test.
#
#   k3s/prod/check-network.sh            all three parts
#   k3s/prod/check-network.sh --keep     keep the probe pods afterwards (to look at them)
#
#   1. traffic   For each pod that talks inside citycare-prod (frontend, api-gateway, the five services) and
#                for a pod with no app label ("intruder"), a short-lived probe pod with the same labels tries
#                a TCP connection to every Service port. NetworkPolicies match on labels, so the probe gets
#                exactly the rules of the pod it stands in for. Expected: open where 50-network-policies.yaml
#                allows it, blocked everywhere else.
#   2. pods      every running pod: not root, no privilege escalation, all capabilities dropped, read-only root
#                filesystem, seccomp RuntimeDefault, no service account token mounted
#   3. accounts  what the ServiceAccounts may do in the Kubernetes API (kubectl auth can-i --list)
#
# The probe pods never receive traffic: their readiness check always fails, so no Service sends them any.
# They run the mysql:8.4 image (already on the node; bash has /dev/tcp) as user 999, and are deleted at the end.
#
# Report: reports/network-<time>.md (copy the tables into Docs/network-security.md). Exit 1 if a check fails.
# Needs: kubectl, jq. Env: TRAINEE_ID, AWS_REGION, PROD_K8S_PORT, ... (lib/access.sh). For a test cluster:
# CHECK_NS=<namespace> CHECK_NO_ACCESS=1 (no SSM tunnel; the current kubectl context).
set -euo pipefail
SELF=$(realpath "$0")
cd "$(dirname "$0")"
# shellcheck source=lib/access.sh
source lib/access.sh

NS=${CHECK_NS:-citycare-prod}
KEEP=""
PROBE_IMAGE=mysql:8.4
TIMEOUT=3 # seconds for one connection attempt

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$SELF"; }
case "${1:-}" in
  "") ;;
  --keep) KEEP=1 ;;
  -h | --help) usage; exit 0 ;;
  *) die "unknown argument: $1 (see --help)" ;;
esac
command -v jq >/dev/null || die "jq is not installed"

# Sources: the pods that open connections inside the namespace, plus one with no app label.
SOURCES=(frontend api-gateway auth-service patient-service appointment-service billing-service notification-service intruder)
# Targets: <service>:<port>
TARGETS=(frontend:80 api-gateway:8000 auth-service:4001 patient-service:4002 appointment-service:4003
         billing-service:4004 notification-service:5000 mongo:27017 mysql:3306 rabbitmq:5672 mailhog:1025)
# What 50-network-policies.yaml allows: target -> the sources that may connect (from this namespace).
# frontend accepts only Traefik (kube-system), so no source here may reach it.
declare -A ALLOWED=(
  [frontend]=""
  [api-gateway]="frontend"
  [auth-service]="api-gateway appointment-service"
  [patient-service]="api-gateway appointment-service"
  [appointment-service]="api-gateway billing-service notification-service"
  [billing-service]="api-gateway"
  [notification-service]="api-gateway"
  [mongo]="auth-service patient-service notification-service"
  [mysql]="appointment-service billing-service"
  [rabbitmq]="auth-service patient-service appointment-service billing-service notification-service"
  [mailhog]="notification-service"
)

REPORTS=$(cd ../.. && pwd)/reports
mkdir -p "$REPORTS"
ID=$(date +%Y%m%d-%H%M%S)
REPORT="$REPORTS/network-$ID.md"
RUN=netcheck-$ID
FAILED=0
TOTAL=0
TRAFFIC_ROWS=()
POD_ROWS=()
SA_ROWS=()

cleanup() {
  if [[ -z $KEEP ]]; then
    kubectl -n "$NS" delete pod -l "citycare/check=$RUN" --wait=false >/dev/null 2>&1 || true
  fi
  prod_close_tunnel
}
trap cleanup EXIT

result() { # <expected> <actual>: sets R to PASS or FAIL and counts it (not in $(...): a subshell loses the count)
  TOTAL=$((TOTAL + 1))
  if [[ $1 == "$2" ]]; then R=PASS; else FAILED=$((FAILED + 1)); R=FAIL; fi
}

# probe_pod <source>: a never-ready pod with the source's labels
probe_pod() {
  local name="probe-$1-$ID" labels
  if [[ $1 == intruder ]]; then
    labels="citycare/check: $RUN"
  else
    labels="app.kubernetes.io/name: $1, citycare/check: $RUN"
  fi
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${name:0:63}
  namespace: $NS
  labels: { $labels }
spec:
  automountServiceAccountToken: false
  restartPolicy: Never
  terminationGracePeriodSeconds: 0
  activeDeadlineSeconds: 900
  securityContext:
    runAsNonRoot: true
    runAsUser: 999
    runAsGroup: 999
    seccompProfile: { type: RuntimeDefault }
  containers:
    - name: probe
      image: $PROBE_IMAGE
      imagePullPolicy: IfNotPresent
      command: [sleep, "900"]
      # Never Ready, so a Service with the same selector never sends it traffic.
      readinessProbe:
        exec: { command: ["false"] }
        periodSeconds: 3600
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: { drop: [ALL] }
      resources:
        requests: { cpu: 10m, memory: 16Mi }
        limits: { cpu: 100m, memory: 64Mi }
YAML
  echo "${name:0:63}"
}

# ---------------------------------------------------------------- access
step "PROD access"
if [[ -z ${CHECK_NO_ACCESS:-} ]]; then
  prod_resolve
  prod_open_tunnel
  prod_kubeconfig
fi

# ---------------------------------------------------------------- 1. traffic
step "1. Traffic between pods (open = TCP connection made, blocked = dropped or refused)"
declare -A POD
for src in "${SOURCES[@]}"; do POD[$src]=$(probe_pod "$src"); done
for src in "${SOURCES[@]}"; do
  kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Running "pod/${POD[$src]}" --timeout=180s >/dev/null \
    || die "probe pod ${POD[$src]} did not start: kubectl -n $NS describe pod ${POD[$src]}"
done
# One exec per source; its connections run in parallel. Output: "<target> <exit code>".
CONNECT_SH='for t in "$@"; do
  ( timeout '"$TIMEOUT"' bash -c "exec 3<>/dev/tcp/${t%:*}/${t#*:}" 2>/dev/null; echo "$t $?" ) &
done; wait'
for src in "${SOURCES[@]}"; do
  out=$(kubectl -n "$NS" exec "${POD[$src]}" -- bash -c "$CONNECT_SH" probe "${TARGETS[@]}")
  for target in "${TARGETS[@]}"; do
    code=$(awk -v t="$target" '$1 == t { print $2 }' <<<"$out")
    case $code in 0) actual=open ;; "") actual=error ;; *) actual=blocked ;; esac
    why=$(case $code in 0) echo connected ;; 124) echo "no answer in ${TIMEOUT} s (dropped)" ;; *) echo "refused or unreachable (exit $code)" ;; esac)
    svc=${target%:*}
    expected=blocked
    [[ " ${ALLOWED[$svc]} " == *" $src "* ]] && expected=open
    result "$expected" "$actual"; r=$R
    TRAFFIC_ROWS+=("| $src | $target | $expected | $actual | $why | $r |")
    printf '%-21s -> %-26s %-8s %-8s %s\n' "$src" "$target" "$expected" "$actual" "$r"
  done
done

# ---------------------------------------------------------------- 2. pods
step "2. securityContext of every running pod"
# One line per container (init containers too): the pod's settings, overridden by the container's own.
# (jq's // would also replace an explicit false, so "or_" checks for null only.)
pods_tsv=$(kubectl -n "$NS" get pods --field-selector=status.phase=Running -o json | jq -r --arg run "$RUN" '
  def or_(a; b): if a == null then b else a end;
  .items[] | select(.metadata.labels["citycare/check"] != $run) | . as $p | ($p.spec.securityContext // {}) as $ps
  | ((.spec.initContainers // []) + .spec.containers)[] | (.securityContext // {}) as $cs | [
    $p.metadata.name, .name,
    (or_($cs.runAsNonRoot; or_($ps.runAsNonRoot; false)) and (or_($cs.runAsUser; or_($ps.runAsUser; 1)) != 0)),
    (or_($cs.allowPrivilegeEscalation; true) == false),
    (($cs.capabilities.drop // []) | index("ALL") != null),
    or_($cs.readOnlyRootFilesystem; false),
    (or_($cs.seccompProfile.type; or_($ps.seccompProfile.type; "none")) == "RuntimeDefault"),
    (or_($p.spec.automountServiceAccountToken; true) == false),
    or_($p.spec.serviceAccountName; "default")
  ] | @tsv')
yn() { [[ $1 == true ]] && echo yes || echo NO; }
while IFS=$'\t' read -r pod ctr nonroot noesc dropall rofs seccomp notoken sa; do
  [[ -n $pod ]] || continue
  # The health-alert Job needs its token: it patches its state ConfigMap (60-health-alert.yaml).
  want_notoken=true
  [[ $sa == health-alert ]] && want_notoken=false
  result "true true true true true $want_notoken" "$nonroot $noesc $dropall $rofs $seccomp $notoken"; r=$R
  POD_ROWS+=("| $pod | $ctr | $(yn "$nonroot") | $(yn "$noesc") | $(yn "$dropall") | $(yn "$rofs") | $(yn "$seccomp") | $(yn "$notoken") | $sa | $r |")
  printf '%-46s %-20s nonroot=%-3s noescalation=%-3s dropALL=%-3s readonly=%-3s seccomp=%-3s notoken=%-3s %s\n' \
    "$pod" "$ctr" "$(yn "$nonroot")" "$(yn "$noesc")" "$(yn "$dropall")" "$(yn "$rofs")" "$(yn "$seccomp")" "$(yn "$notoken")" "$r"
done <<<"$pods_tsv"

# ---------------------------------------------------------------- 3. service accounts
step "3. ServiceAccounts: what each may do in the Kubernetes API"
# Every identity may read the discovery URLs (/api, /healthz, ...) and review itself: not counted.
# Expected: nothing, except health-alert, whose Role lets it get and patch its own state ConfigMap.
declare -A SA_EXPECTED=([health-alert]="configmaps [] [health-alert-state] [get patch]")
for sa in $(kubectl -n "$NS" get serviceaccounts -o jsonpath='{.items[*].metadata.name}'); do
  rights=$(kubectl auth can-i --list -n "$NS" --as="system:serviceaccount:$NS:$sa" \
    | awk 'NR > 1' | grep -Ev '^\s*\[/|^self(subject)' | sed -E 's/ +/ /g; s/ $//' | sort | paste -sd';' || true)
  expected=${SA_EXPECTED[$sa]:-}
  result "$expected" "$rights"; r=$R
  SA_ROWS+=("| $sa | ${rights:-none} | ${expected:-none} | $r |")
  printf '%-20s %-55s %s\n' "$sa" "${rights:-none}" "$r"
done

# ---------------------------------------------------------------- report
{
  echo "# Network and pod security check $ID ($NS)"
  echo
  echo "From \`k3s/prod/check-network.sh\`. $((TOTAL - FAILED)) of $TOTAL checks passed."
  echo
  echo "## 1. Traffic between pods"
  echo
  echo "A probe pod with the source's labels connects to each Service port (${TIMEOUT} s timeout)."
  echo
  echo "| Source | Target | Expected | Actual | How | Result |"
  echo "|---|---|---|---|---|---|"
  printf '%s\n' "${TRAFFIC_ROWS[@]}"
  echo
  echo "## 2. securityContext"
  echo
  echo "| Pod | Container | Not root | No escalation | Drop ALL | Read-only FS | Seccomp | No SA token | ServiceAccount | Result |"
  echo "|---|---|---|---|---|---|---|---|---|---|"
  printf '%s\n' "${POD_ROWS[@]}"
  echo
  echo "## 3. ServiceAccounts"
  echo
  echo "| ServiceAccount | Kubernetes API rights (besides discovery) | Expected | Result |"
  echo "|---|---|---|---|"
  printf '%s\n' "${SA_ROWS[@]}"
} > "$REPORT"

step "Done: $((TOTAL - FAILED)) of $TOTAL checks passed"
echo "Report: $REPORT"
((FAILED == 0))
