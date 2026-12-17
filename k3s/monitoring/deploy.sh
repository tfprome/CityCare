#!/usr/bin/env bash
# Deploy the CityCare monitoring stack (namespace "monitoring") to DEV or PROD. Safe to run again at any time.
#
#   ./deploy.sh dev     the cluster of the current kubectl context (the Jenkins VM's k3s, or WSL k3s)
#   ./deploy.sh prod    the PROD node on AWS, through SSM (same access as k3s/prod/deploy.sh)
#
# What it deploys: Prometheus, Alertmanager, Loki, Alloy, kube-state-metrics, node-exporter and Grafana,
# from the manifests here (NN-*.yaml). Configuration lives in files, turned into ConfigMaps here:
#   config/prometheus.yml + rules/*.yaml   Prometheus (scrape jobs, alert and SLO rules)
#   alertmanager/<env>.yml + *.tmpl        Alertmanager (DEV: MailHog email; PROD: SNS)
#   config/loki.yaml, config/alloy.alloy   logs
#   config/grafana-*.yaml, dashboards/     Grafana datasources and dashboards
# A component restarts only when its own configuration changed (pod annotation citycare/config-hash).
# The database exporters run in the app namespace and are deployed by k3s/<env>/deploy.sh.
#
# Grafana login: user admin; the password is in Secret monitoring/grafana-admin. DEV: generated here once.
# PROD: SSM parameter /trainee-<id>/citycare/grafana-admin-password (infra/scripts/prod-secrets.sh).
# Never printed, never on a command line, never on disk.
#
# Needs: kubectl, sed, sha256sum; openssl (dev); aws + session-manager-plugin (prod).
# Env overrides (prod): see k3s/prod/lib/access.sh (TRAINEE_ID, AWS_REGION, PROD_K8S_PORT, ...).
set -euo pipefail
shopt -s nullglob   # an empty rules/ or dashboards/ is fine
cd "$(dirname "$0")"

ENV=${1:-}
case "$ENV" in
  dev|prod) ;;
  -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
  *) echo "Usage: $0 dev|prod (see --help)" >&2; exit 2 ;;
esac
NS=monitoring
APP_NS=citycare-$ENV
COMPONENTS=(prometheus alertmanager loki alloy kube-state-metrics grafana)

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- 1. cluster access
step "Cluster access ($ENV)"
for tool in kubectl sed sha256sum; do command -v "$tool" >/dev/null || die "'$tool' is not installed"; done
if [[ $ENV == prod ]]; then
  # shellcheck source=../prod/lib/access.sh
  source ../prod/lib/access.sh
  prod_resolve
  trap prod_close_tunnel EXIT
  prod_open_tunnel
  prod_kubeconfig
else
  command -v openssl >/dev/null || die "'openssl' is not installed"
  kubectl cluster-info >/dev/null 2>&1 || die "kubectl cannot reach the cluster (context: $(kubectl config current-context 2>/dev/null || echo none))"
  echo "cluster: $(kubectl config current-context), node(s): $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}')"
fi
kubectl get namespace "$APP_NS" >/dev/null 2>&1 \
  || echo "note: namespace $APP_NS does not exist yet; its targets appear once the app is deployed"

# ---------------------------------------------------------------- 2. render
# Fills in the environment; the result goes to a temp directory that is removed on exit.
WORK=$(mktemp -d)
if [[ $ENV == prod ]]; then trap 'prod_close_tunnel; rm -rf "$WORK"' EXIT; else trap 'rm -rf "$WORK"' EXIT; fi
render() {
  sed -e "s#APP_NS#${APP_NS}#g" -e "s#citycare-ENV#citycare-${ENV}#g" -e "s#environment: ENV\$#environment: ${ENV}#" \
      -e "s#SNS_TOPIC_ARN#${SNS_TOPIC_ARN:-}#g" -e "s#ALERT_ROLE_ARN#${ALERT_ROLE_ARN:-}#g" "$1"
}
mkdir -p "$WORK"/{prometheus,rules,alertmanager,loki,alloy,grafana,dashboards}
render config/prometheus.yml > "$WORK/prometheus/prometheus.yml"
for f in rules/*.yaml; do cp "$f" "$WORK/rules/"; done
for f in dashboards/*.json; do cp "$f" "$WORK/dashboards/"; done
render "alertmanager/$ENV.yml" > "$WORK/alertmanager/alertmanager.yml"
cp alertmanager/*.tmpl "$WORK/alertmanager/"
cp config/loki.yaml "$WORK/loki/loki.yaml"
render config/alloy.alloy > "$WORK/alloy/config.alloy"
cp config/grafana-datasources.yaml config/grafana-dashboards.yaml "$WORK/grafana/"
if [[ $ENV == prod ]]; then
  grep -q 'arn:aws:sns:' "$WORK/alertmanager/alertmanager.yml" || die "SNS_TOPIC_ARN was not filled in"
fi

# One hash per component: its pod restarts only when its configuration changed.
hash_of() { cat "$@" | sha256sum | cut -c1-16; }
declare -A HASH=(
  [prometheus]=$(hash_of "$WORK"/prometheus/* "$WORK"/rules/* /dev/null)
  [alertmanager]=$(hash_of "$WORK"/alertmanager/*)
  [loki]=$(hash_of "$WORK"/loki/*)
  [alloy]=$(hash_of "$WORK"/alloy/*)
  [grafana]=$(hash_of "$WORK"/grafana/*)
)

apply() {
  local expr=()
  for c in "${!HASH[@]}"; do expr+=(-e "s#citycare/config-hash: ${c}\$#citycare/config-hash: \"${HASH[$c]}\"#"); done
  for f in "$@"; do render "$f" | sed "${expr[@]}" | kubectl apply -f -; done
}

# Builds ConfigMap <name> from a directory. Server-side apply: dashboards can be larger than the
# 256 KB that client-side apply keeps in an annotation.
configmap() {
  kubectl -n "$NS" create configmap "$1" --from-file="$2" --dry-run=client -o yaml \
    | kubectl label --local -f - -o yaml app.kubernetes.io/part-of=citycare-monitoring \
    | kubectl apply --server-side --force-conflicts --field-manager=citycare-deploy -f - | sed 's/^/        /'
}

# ---------------------------------------------------------------- 3. namespace and permissions
step "Namespace and RBAC"
apply 00-namespace-rbac.yaml

# ---------------------------------------------------------------- 4. Grafana login
step "Grafana admin secret"
put_grafana_secret() {
  kubectl -n "$NS" create secret generic grafana-admin --from-env-file=/dev/stdin --dry-run=client -o yaml \
    | kubectl label --local -f - -o yaml app.kubernetes.io/part-of=citycare-monitoring \
    | kubectl apply -f - | sed 's/^/        /'
}
if [[ $ENV == prod ]]; then
  param="/trainee-${TRAINEE_ID}/citycare/grafana-admin-password"
  pw=$(aws ssm get-parameter --with-decryption --name "$param" --query Parameter.Value --output text 2>/dev/null) \
    || die "SSM parameter $param is missing. Run infra/scripts/prod-secrets.sh"
  printf '%s\n' "GF_SECURITY_ADMIN_USER=admin" "GF_SECURITY_ADMIN_PASSWORD=$pw" | put_grafana_secret
  unset pw
elif kubectl -n "$NS" get secret grafana-admin >/dev/null 2>&1; then
  echo "keep    grafana-admin"
else
  printf '%s\n' "GF_SECURITY_ADMIN_USER=admin" "GF_SECURITY_ADMIN_PASSWORD=$(openssl rand -hex 16)" | put_grafana_secret
fi

# ---------------------------------------------------------------- 5. configuration
step "Configuration"
configmap prometheus-config "$WORK/prometheus"
configmap prometheus-rules "$WORK/rules"
configmap alertmanager-config "$WORK/alertmanager"
configmap loki-config "$WORK/loki"
configmap alloy-config "$WORK/alloy"
configmap grafana-provisioning "$WORK/grafana"
configmap grafana-dashboards "$WORK/dashboards"

# ---------------------------------------------------------------- 6. components
step "Components"
apply 1[0-9]-*.yaml 20-*.yaml 50-network-policies.yaml

# 10 minutes: the first deploy pulls ~1 GB of images (on WSL k3s that took 9 minutes once).
failed=()
for c in "${COMPONENTS[@]}"; do
  kubectl -n "$NS" rollout status "deployment/$c" --timeout=600s || failed+=("$c")
done
kubectl -n monitoring-host rollout status daemonset/node-exporter --timeout=300s || failed+=(node-exporter)

# ---------------------------------------------------------------- 7. summary
step "Status"
kubectl -n "$NS" get pods -o wide
kubectl -n monitoring-host get pods -o wide
if ((${#failed[@]})); then
  echo
  echo "Not ready: ${failed[*]}"
  echo "Look at: kubectl -n $NS describe pod -l app.kubernetes.io/name=${failed[0]}"
  echo "         kubectl -n $NS logs deploy/${failed[0]}"
  exit 1
fi
kc=kubectl
[[ $ENV == prod ]] && kc="KUBECONFIG=$PROD_KUBECONFIG kubectl"
cat <<EOF

Monitoring is up in $ENV ($APP_NS is watched).
Grafana:      $kc -n $NS port-forward svc/grafana 3000:3000            -> http://localhost:3000 (user admin)
              password: $kc -n $NS get secret grafana-admin -o jsonpath='{.data.GF_SECURITY_ADMIN_PASSWORD}' | base64 -d
Prometheus:   $kc -n $NS port-forward svc/prometheus 9090:9090         -> http://localhost:9090/targets
Alertmanager: $kc -n $NS port-forward svc/alertmanager 9093:9093       -> http://localhost:9093
EOF
[[ $ENV == prod ]] && echo "(PROD: keep the SSM tunnel to the k3s API open while you port-forward; see k3s/prod/README.md)"
exit 0
