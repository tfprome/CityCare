# shellcheck shell=bash
# Shared access to the PROD k3s node. Sourced by k3s/prod/deploy.sh and ci/scripts/deploy-prod.sh,
# so one tunnel can stay open across deploy, smoke test and rollback.
#
#   prod_resolve              sets ACCOUNT_ID, REGISTRY, INSTANCE_ID, ALERT_ROLE_ARN, BACKUP_ROLE_ARN, SNS_TOPIC_ARN
#   prod_open_tunnel          SSM port-forward of the k3s API to 127.0.0.1:$PROD_K8S_PORT (reuses an open one)
#   prod_kubeconfig           downloads $PROD_KUBECONFIG from S3, exports KUBECONFIG and checks kubectl
#   prod_close_tunnel         closes the tunnel, only if prod_open_tunnel opened it
#   prod_public_ip            prints the node's public IP (it changes at every start)
#   prod_images               prints what PROD runs: "commit <sha>" and one "<service> sha256:<digest>" per service
#   prod_save_images          keeps that list in $PROD_IMAGES_S3_URI, for a rebuild (infra/scripts/prod-up.sh)
#
# Node mode (CITYCARE_ON_NODE=1): the scripts run ON the PROD node, as Jenkins does through SSM Run
# Command (k3s/prod/node-run.sh). Its CI role may not open SSM sessions (trainee permissions boundary).
# Then there is no tunnel: kubectl uses the local k3s (/etc/rancher/k3s/k3s.yaml), AWS calls use the
# node role, and the instance ID and public IP come from the instance metadata (IMDSv2).
#
# Where the values come from, in this order:
#   1. the environment (INSTANCE_ID, ALERT_ROLE_ARN, BACKUP_ROLE_ARN, SNS_TOPIC_ARN), for example set by Jenkins;
#   2. `terraform output` in infra/terraform/prod (the engineer's PC);
#   3. the naming rule trainee-<id>-citycare-<type>-<role> (the Jenkins VM has no Terraform).
#      The AWS guardrails enforce that rule, so it always names the real resources.
#      EXPORT_ROLE_ARN (data-extract) always comes from the environment or this rule.
#
# Env overrides: TRAINEE_ID (30256), AWS_REGION (us-east-1), PROD_K8S_PORT (16443),
#   PROD_KUBECONFIG (~/.kube/citycare-prod.yaml), TF_DIR (infra/terraform/prod),
#   KUBECONFIG_S3_URI (s3://trainee-<id>-citycare-s3-backup1/k3s/kubeconfig.yaml, uploaded by the node).

PROD_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TRAINEE_ID=${TRAINEE_ID:-30256}
export AWS_REGION=${AWS_REGION:-us-east-1}
PREFIX="trainee-${TRAINEE_ID}-citycare"
PROD_K8S_PORT=${PROD_K8S_PORT:-16443}
PROD_KUBECONFIG=${PROD_KUBECONFIG:-$HOME/.kube/citycare-prod.yaml}
TF_DIR=${TF_DIR:-$PROD_LIB_DIR/../../../infra/terraform/prod}
KUBECONFIG_S3_URI=${KUBECONFIG_S3_URI:-s3://${PREFIX}-s3-backup1/k3s/kubeconfig.yaml}
# What PROD runs now. Services are released one by one, so no single commit tag describes PROD. Written after
# every deploy and rollback; it outlives the server, so a rebuild works even when the old one is dead.
PROD_IMAGES_S3_URI=${PROD_IMAGES_S3_URI:-s3://${PREFIX}-s3-backup1/ci/runs/current/images.txt}
PROD_APPS=(auth-service patient-service appointment-service billing-service notification-service api-gateway frontend)
PROD_TUNNEL_PID=""

_prod_die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

_prod_on_node() { [[ ${CITYCARE_ON_NODE:-} == 1 ]]; }

# Instance metadata (IMDSv2), only in node mode: _prod_imds instance-id | public-ipv4
_prod_imds() {
  local token
  token=$(curl -sf -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60') \
    && curl -sf -H "X-aws-ec2-metadata-token: $token" "http://169.254.169.254/latest/meta-data/$1"
}

# Prints a terraform output, or nothing when Terraform or its state is not available here.
_prod_tf_out() {
  command -v terraform >/dev/null || return 0
  terraform -chdir="$TF_DIR" output -raw "$1" 2>/dev/null || true
}

prod_resolve() {
  if _prod_on_node; then
    for tool in aws kubectl curl; do
      command -v "$tool" >/dev/null || _prod_die "'$tool' is not installed on the node"
    done
    ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text 2>/dev/null) \
      || _prod_die "the node role gives no AWS credentials (aws sts get-caller-identity failed)"
    REGISTRY="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
    EXPORT_ROLE_ARN=${EXPORT_ROLE_ARN:-arn:aws:iam::${ACCOUNT_ID}:role/${PREFIX}-role-export}
    INSTANCE_ID=${INSTANCE_ID:-$(_prod_imds instance-id)} || _prod_die "could not read the instance ID from IMDS"
    ALERT_ROLE_ARN=${ALERT_ROLE_ARN:-arn:aws:iam::${ACCOUNT_ID}:role/${PREFIX}-role-alert}
    BACKUP_ROLE_ARN=${BACKUP_ROLE_ARN:-arn:aws:iam::${ACCOUNT_ID}:role/${PREFIX}-role-backup}
    SNS_TOPIC_ARN=${SNS_TOPIC_ARN:-arn:aws:sns:${AWS_REGION}:${ACCOUNT_ID}:${PREFIX}-sns-alerts}
    echo "account $ACCOUNT_ID, region $AWS_REGION, instance $INSTANCE_ID; running on the node"
    return 0
  fi
  for tool in aws session-manager-plugin kubectl; do
    command -v "$tool" >/dev/null || _prod_die "'$tool' is not installed"
  done
  ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text 2>/dev/null) \
    || _prod_die "no AWS credentials (aws configure, or AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY)"
  REGISTRY="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
  EXPORT_ROLE_ARN=${EXPORT_ROLE_ARN:-arn:aws:iam::${ACCOUNT_ID}:role/${PREFIX}-role-export}

  local source=env
  if [[ -z ${INSTANCE_ID:-} || -z ${ALERT_ROLE_ARN:-} || -z ${SNS_TOPIC_ARN:-} || -z ${BACKUP_ROLE_ARN:-} ]]; then
    source=terraform
    INSTANCE_ID=${INSTANCE_ID:-$(_prod_tf_out instance_id)}
    ALERT_ROLE_ARN=${ALERT_ROLE_ARN:-$(_prod_tf_out alert_role_arn)}
    BACKUP_ROLE_ARN=${BACKUP_ROLE_ARN:-$(_prod_tf_out backup_role_arn)}
    SNS_TOPIC_ARN=${SNS_TOPIC_ARN:-$(_prod_tf_out sns_topic_arn)}
  fi
  if [[ -z $INSTANCE_ID || -z $ALERT_ROLE_ARN || -z $SNS_TOPIC_ARN || -z $BACKUP_ROLE_ARN ]]; then
    source="naming rule"
    if [[ -z $INSTANCE_ID ]]; then
      local ids
      ids=$(aws ec2 describe-instances \
        --filters "Name=tag:Name,Values=${PREFIX}-ec2-app-01" \
                  "Name=instance-state-name,Values=pending,running,stopping,stopped" \
        --query 'Reservations[].Instances[].InstanceId' --output text)
      read -r -a ids_arr <<<"$ids"
      ((${#ids_arr[@]} == 1)) \
        || _prod_die "expected 1 instance named ${PREFIX}-ec2-app-01, found ${#ids_arr[@]} (${ids:-none}). Is PROD applied?"
      INSTANCE_ID=${ids_arr[0]}
    fi
    ALERT_ROLE_ARN=${ALERT_ROLE_ARN:-arn:aws:iam::${ACCOUNT_ID}:role/${PREFIX}-role-alert}
    BACKUP_ROLE_ARN=${BACKUP_ROLE_ARN:-arn:aws:iam::${ACCOUNT_ID}:role/${PREFIX}-role-backup}
    SNS_TOPIC_ARN=${SNS_TOPIC_ARN:-arn:aws:sns:${AWS_REGION}:${ACCOUNT_ID}:${PREFIX}-sns-alerts}
  fi

  local state
  state=$(aws ec2 describe-instances --instance-ids "$INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].State.Name' --output text)
  [[ $state == running ]] \
    || _prod_die "instance $INSTANCE_ID is '$state'. Start it: aws ec2 start-instances --instance-ids $INSTANCE_ID (then wait ~2 minutes)"
  echo "account $ACCOUNT_ID, region $AWS_REGION, instance $INSTANCE_ID ($state); values from: $source"
}

_prod_port_open() { (exec 3<>"/dev/tcp/127.0.0.1/$PROD_K8S_PORT") 2>/dev/null; }

prod_open_tunnel() {
  if _prod_on_node; then
    echo "on the node: kubectl uses the local k3s API, no tunnel"
    return 0
  fi
  if _prod_port_open; then
    echo "tunnel already open on 127.0.0.1:$PROD_K8S_PORT"
    return 0
  fi
  aws ssm start-session --target "$INSTANCE_ID" --document-name AWS-StartPortForwardingSession \
    --parameters "portNumber=6443,localPortNumber=$PROD_K8S_PORT" </dev/null >/dev/null 2>&1 &
  PROD_TUNNEL_PID=$!
  for _ in $(seq 1 60); do _prod_port_open && break; sleep 1; done
  _prod_port_open || _prod_die "the SSM tunnel did not open (is the SSM agent online? aws ssm describe-instance-information)"
  echo "tunnel opened on 127.0.0.1:$PROD_K8S_PORT (pid $PROD_TUNNEL_PID)"
}

prod_close_tunnel() {
  [[ -n $PROD_TUNNEL_PID ]] || return 0
  pkill -P "$PROD_TUNNEL_PID" 2>/dev/null || true
  kill "$PROD_TUNNEL_PID" 2>/dev/null || true
  PROD_TUNNEL_PID=""
}

# The node uploads its kubeconfig to $KUBECONFIG_S3_URI on every boot (user_data step 5): the trainee
# user may not use SSM Run Command. It is downloaded on every run, so a rebuilt node (new k3s CA) is
# picked up without a flag, and kept at $PROD_KUBECONFIG, mode 0600. It is the k3s admin credential:
# never commit or share it. --refresh is still accepted and changes nothing.
prod_kubeconfig() {
  if _prod_on_node; then
    PROD_KUBECONFIG=/etc/rancher/k3s/k3s.yaml
    export KUBECONFIG=$PROD_KUBECONFIG
    kubectl get nodes >/dev/null 2>&1 || _prod_die "kubectl cannot reach the local k3s ($KUBECONFIG)"
    echo "node(s): $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}')"
    return 0
  fi
  echo "fetching the kubeconfig from $KUBECONFIG_S3_URI"
  local tmp
  mkdir -p "$(dirname "$PROD_KUBECONFIG")"
  tmp=$(umask 077; mktemp "$PROD_KUBECONFIG.XXXX")
  if ! aws s3 cp --only-show-errors "$KUBECONFIG_S3_URI" - > "$tmp"; then
    rm -f "$tmp"
    _prod_die "could not download $KUBECONFIG_S3_URI. The node uploads it at boot: wait ~3 minutes after a start or rebuild, else on the node: systemctl status citycare-kubeconfig-publish"
  fi
  sed -i -E -e "s#server: https://127.0.0.1:6443#server: https://127.0.0.1:$PROD_K8S_PORT#" \
            -e 's/(name|cluster|user|current-context): default$/\1: citycare-prod/' "$tmp"
  grep -q "127.0.0.1:$PROD_K8S_PORT" "$tmp" || { rm -f "$tmp"; _prod_die "the kubeconfig from $KUBECONFIG_S3_URI looks wrong"; }
  mv "$tmp" "$PROD_KUBECONFIG"
  export KUBECONFIG=$PROD_KUBECONFIG
  kubectl get nodes >/dev/null 2>&1 \
    || _prod_die "kubectl cannot reach PROD through the tunnel. If the node was just rebuilt, wait until it has uploaded its new kubeconfig (~3 minutes) and run again"
  echo "node(s): $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}')"
}

prod_public_ip() {
  if _prod_on_node; then
    _prod_imds public-ipv4
  else
    aws ec2 describe-instances --instance-ids "$INSTANCE_ID" \
      --query 'Reservations[0].Instances[0].PublicIpAddress' --output text
  fi
}

# Needs kubectl access. Returns 1 when a service does not run an ECR image by digest. The commit is the one
# whose manifests were deployed last (deploy.sh keeps it as an annotation on the namespace).
prod_images() {
  local app img commit
  commit=$(kubectl get namespace citycare-prod -o jsonpath='{.metadata.annotations.citycare/deployed-commit}' 2>/dev/null || true)
  echo "commit ${commit:-unknown}"
  for app in "${PROD_APPS[@]}"; do
    img=$(kubectl -n citycare-prod get deployment "$app" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
    [[ $img =~ @(sha256:[0-9a-f]{64})$ ]] || { echo "$app does not run an ECR image by digest" >&2; return 1; }
    echo "$app ${BASH_REMATCH[1]}"
  done
}

# Never fails a deploy: PROD runs fine without the list, only a rebuild needs it.
prod_save_images() {
  local list
  if list=$(prod_images) && aws s3 cp --only-show-errors - "$PROD_IMAGES_S3_URI" <<<"$list"; then
    echo "image list saved to $PROD_IMAGES_S3_URI"
  else
    echo "WARNING: could not save the list of running images to $PROD_IMAGES_S3_URI" >&2
  fi
}

# The login of the PROD smoke test, from the environment or typed in. Exported for this run only.
prod_ask_smoke_login() {
  if [[ -z ${SMOKE_USER:-} ]]; then read -r -p "Smoke test login (admin email): " SMOKE_USER; fi
  if [[ -z ${SMOKE_PASSWORD:-} ]]; then read -r -s -p "Smoke test password: " SMOKE_PASSWORD; echo; fi
  [[ -n $SMOKE_USER && -n $SMOKE_PASSWORD ]] || _prod_die "the smoke test needs a login (SMOKE_USER, SMOKE_PASSWORD)"
  export SMOKE_USER SMOKE_PASSWORD
}
