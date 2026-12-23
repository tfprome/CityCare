#!/usr/bin/env bash
# Create the CityCare PROD secrets in SSM Parameter Store, only where they are missing.
#
#   infra/scripts/prod-secrets.sh            create missing parameters; never change an existing one
#   infra/scripts/prod-secrets.sh --list     list the parameter names (never the values)
#   infra/scripts/prod-secrets.sh --delete   delete every parameter under the path (handover only)
#
# Why a script and not Terraform: an aws_ssm_parameter resource would copy each value into the
# Terraform state, and a `terraform destroy` of PROD would delete the passwords while the data
# volume (infra/terraform/persistent) keeps the databases that use them. These parameters live
# as long as the data volume: created before the first PROD apply, deleted at handover only.
#
# Values are generated with openssl and handed to the AWS CLI in a 0600 temp file in /dev/shm
# (RAM), emptied after each call and removed on exit: never printed, never on a command line,
# never written to disk. (AWS CLI 2.38 can't read --cli-input-json from a pipe, file:///dev/stdin.) Only the root secrets are stored; deploy.sh derives the
# per-service connection strings from them, as k3s/dev/deploy.sh does in DEV.
#
# Every parameter under the path comes from this script, except databricks-token (entered by hand
# from Databricks, see data/scripts/extract.sh). New parameters get the Description "Created by
# infra/scripts/prod-secrets.sh", and every AWS call of this script carries app/citycare-prod-secrets in
# its user agent (AWS_SDK_UA_APP_ID), so CloudTrail shows which calls came from it.
#
# Rotating a DB password: change it in the database first, then overwrite the parameter by hand,
# then restart the pod. Never change the parameter alone (the Runbook has the steps).
#
# Env overrides: TRAINEE_ID (default 30256), AWS_REGION (default us-east-1).
set -euo pipefail

TRAINEE_ID=${TRAINEE_ID:-30256}
export AWS_REGION=${AWS_REGION:-us-east-1}
export AWS_SDK_UA_APP_ID=citycare-prod-secrets   # CloudTrail userAgent: ... app/citycare-prod-secrets
PATH_PREFIX="/trainee-${TRAINEE_ID}/citycare"
NAME_PREFIX="trainee-${TRAINEE_ID}-citycare-param"

# name : bytes of randomness (hex, so the value is twice as long)
SECRETS=(
  mongo-root-password:24
  auth-db-password:24
  patient-db-password:24
  notification-db-password:24
  mysql-root-password:24
  appointment-db-password:24
  billing-db-password:24
  rabbitmq-password:24
  jwt-secret:32
  internal-api-key:32
  mysql-exporter-password:24
  mongo-exporter-password:24
  backup-db-password:24
  extract-db-password:24
  rabbitmq-auth-password:24
  rabbitmq-patient-password:24
  rabbitmq-appointment-password:24
  rabbitmq-billing-password:24
  rabbitmq-notification-password:24
  grafana-admin-password:16
)
# Not generated here: databricks-token (comes from Databricks; put it in by hand, see data/scripts/extract.sh).

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
for tool in aws openssl; do command -v "$tool" >/dev/null || die "'$tool' is not installed"; done
aws sts get-caller-identity >/dev/null 2>&1 || die "no AWS credentials (aws configure / aws sso login)"

exists() { aws ssm get-parameter --name "$1" --query Parameter.Name --output text >/dev/null 2>&1; }

list() {
  aws ssm get-parameters-by-path --path "$PATH_PREFIX" --recursive \
    --query 'Parameters[].Name' --output text | tr '\t' '\n' | sort
}

case "${1:-}" in
  --list)
    list
    exit 0 ;;
  --delete)
    names=$(list)
    [ -n "$names" ] || { echo "nothing under $PATH_PREFIX"; exit 0; }
    echo "$names"
    echo
    echo "This deletes the PROD secrets above. The databases on the data volume can no longer be"
    echo "opened with them. Do this only at handover, after the PROD stack is destroyed."
    read -r -p "Type the path ($PATH_PREFIX) to confirm: " answer
    [ "$answer" = "$PATH_PREFIX" ] || die "not confirmed, nothing deleted"
    # delete-parameters takes at most 10 names per call.
    echo "$names" | xargs -n 10 aws ssm delete-parameters --names >/dev/null
    echo "deleted"
    exit 0 ;;
  "") ;;
  -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
  *) die "unknown option: $1 (see --help)" ;;
esac

SECRETS_TMPDIR=/dev/shm
[ -d "$SECRETS_TMPDIR" ] || SECRETS_TMPDIR=${TMPDIR:-/tmp}
tmp=$(umask 077; mktemp "$SECRETS_TMPDIR/citycare-param.XXXXXX")
trap 'rm -f "$tmp"' EXIT

for entry in "${SECRETS[@]}"; do
  name=${entry%%:*}
  bytes=${entry##*:}
  param="$PATH_PREFIX/$name"

  if exists "$param"; then
    echo "keep    $param"
    continue
  fi

  # The JSON goes through the temp file, so the value is never on a command line (ps, shell history).
  printf '{"Name":"%s","Description":"%s","Type":"SecureString","Value":"%s","Tier":"Standard","Tags":[%s]}' \
    "$param" "Created by infra/scripts/prod-secrets.sh; the value is generated here and never in Git" \
    "$(openssl rand -hex "$bytes")" \
    "$(printf '{"Key":"%s","Value":"%s"},' \
        Name "$NAME_PREFIX-$name" \
        Owner "trainee-$TRAINEE_ID" \
        Project citycare \
        Environment prod \
        CostCenter bjit-academy-ysd6-devops-cloud-final-project | sed 's/,$//')" > "$tmp"
  aws ssm put-parameter --cli-input-json "file://$tmp" >/dev/null
  : > "$tmp"
  echo "create  $param"
done
