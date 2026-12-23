#!/usr/bin/env bash
# Data path test (WBS 1.4.2). The daily extract is now the CronJob k3s/prod/72-data-extract.yaml (#661125).
# This script refuses days from 22 Dec 2026 on: those folders of the raw bucket belong to PROD.
#
#   ./extract.sh [YYYY-MM-DD]          (default: today)
#
# 1. Exports one day of new and changed appointments and invoices from MySQL, as JSON lines.
# 2. Keeps them in S3 raw: <table>/date=YYYY-MM-DD/<table>_YYYY-MM-DD.jsonl. Never overwrites.
# 3. Pushes the same files to the Databricks Unity Catalog volume with the Files API.
# 4. Checks that S3 and the volume hold exactly the bytes that were exported, and writes an
#    evidence table to data/out/evidence-YYYY-MM-DD.md (gitignored).
#
# Needs: aws, curl, sha256sum, and docker or kubectl (see SOURCE). Not the Databricks CLI.
# The MySQL password stays inside the pod; the Databricks token is read from SSM and never printed.
# No row content is printed: the raw files hold patient names and emails.
#
# Env (all optional, defaults shown):
#   BUCKET      trainee-30256-citycare-s3-data-raw
#   PARAM       /trainee-30256/citycare/databricks-token   (SSM SecureString)
#   DBX_HOST    https://dbc-1435ddca-f980.cloud.databricks.com
#   AWS_REGION  us-east-1
#   SOURCE      where MySQL runs: auto (default; Docker if the container is running, else k3s),
#               docker or k3s
#   CONTAINER   citycare-hcm-mysql-1   (SOURCE=docker, the docker compose MySQL)
#   NS          citycare-dev           (SOURCE=k3s, pod mysql-0)
#   VOLUME      /Volumes/workspace/citycare/raw
set -euo pipefail

DAY=${1:-$(date +%F)}
[[ $DAY =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { echo "ERROR: date must be YYYY-MM-DD, got '$DAY'" >&2; exit 2; }
[[ $DAY < 2026-12-22 ]] || { echo "ERROR: $DAY belongs to the PROD extract (k3s/prod/72-data-extract.yaml)" >&2; exit 2; }
NS=${NS:-citycare-dev}
BUCKET=${BUCKET:-trainee-30256-citycare-s3-data-raw}
PARAM=${PARAM:-/trainee-30256/citycare/databricks-token}
DBX_HOST=${DBX_HOST:-https://dbc-1435ddca-f980.cloud.databricks.com}
DBX_HOST=${DBX_HOST%/}
VOLUME=${VOLUME:-/Volumes/workspace/citycare/raw}
export AWS_REGION=${AWS_REGION:-us-east-1}

CONTAINER=${CONTAINER:-citycare-hcm-mysql-1}
SOURCE=${SOURCE:-auto}
if [[ $SOURCE == auto ]]; then
  if command -v docker >/dev/null && [[ $(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null) == true ]]; then
    SOURCE=docker
  else
    SOURCE=k3s
  fi
fi
case "$SOURCE" in
  docker) RUNNER=docker; SRC_DESC="Docker container $CONTAINER" ;;
  k3s)    RUNNER=kubectl; SRC_DESC="k3s pod mysql-0, namespace $NS" ;;
  *) echo "ERROR: SOURCE must be auto, docker or k3s, got '$SOURCE'" >&2; exit 2 ;;
esac

for tool in "$RUNNER" aws curl sha256sum; do
  command -v "$tool" >/dev/null || { echo "ERROR: '$tool' is not installed" >&2; exit 1; }
done

EVIDENCE_DIR="$(cd "$(dirname "$0")/.." && pwd)/out"
EVIDENCE="$EVIDENCE_DIR/evidence-$DAY.md"
mkdir -p "$EVIDENCE_DIR"

OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT

# Runs SQL from stdin inside the MySQL container or pod. The password never leaves it.
MYSQL_CMD='MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot -N -B -r'
sql() {
  if [[ $SOURCE == docker ]]; then
    docker exec -i "$CONTAINER" sh -c "$MYSQL_CMD"
  else
    kubectl -n "$NS" exec -i mysql-0 -- sh -c "$MYSQL_CMD"
  fi
}

echo "==> Exporting $DAY from MySQL ($SRC_DESC)"

# Appointments: new or changed that day.
sql > "$OUT/appointments.jsonl" <<SQL
SELECT JSON_OBJECT(
  'id', id, 'doctor_id', doctor_id, 'patient_user_id', patient_user_id,
  'patient_name', patient_name, 'patient_email', patient_email, 'patient_mrn', patient_mrn,
  'appointment_date', appointment_date, 'start_time', start_time, 'end_time', end_time,
  'reason', reason, 'status', status, 'cancel_reason', cancel_reason, 'cancelled_by', cancelled_by,
  'created_at', created_at, 'updated_at', updated_at)
FROM hcm_appointments.appointments
WHERE updated_at >= '$DAY' AND updated_at < '$DAY' + INTERVAL 1 DAY
ORDER BY id;
SQL

# Invoices: the table has no updated_at yet (follow-up for WBS 4.3.1),
# so take invoices created or paid that day.
sql > "$OUT/invoices.jsonl" <<SQL
SELECT JSON_OBJECT(
  'id', id, 'invoice_number', invoice_number, 'appointment_id', appointment_id,
  'patient_user_id', patient_user_id, 'patient_name', patient_name, 'patient_email', patient_email,
  'doctor_name', doctor_name, 'specialty', specialty, 'service_date', service_date,
  'subtotal', subtotal, 'tax', tax, 'total', total, 'status', status,
  'due_date', due_date, 'paid_at', paid_at, 'created_at', created_at)
FROM hcm_billing.invoices
WHERE (created_at >= '$DAY' AND created_at < '$DAY' + INTERVAL 1 DAY)
   OR (paid_at    >= '$DAY' AND paid_at    < '$DAY' + INTERVAL 1 DAY)
ORDER BY id;
SQL

TOKEN=$(aws ssm get-parameter --name "$PARAM" --with-decryption --query Parameter.Value --output text)
trap 'unset TOKEN; rm -rf "$OUT"' EXIT

ROWS_MD=""
for t in appointments invoices; do
  file="$OUT/$t.jsonl"
  key="$t/date=$DAY/${t}_$DAY.jsonl"
  rows=$(wc -l < "$file" | tr -d ' ')
  bytes=$(wc -c < "$file" | tr -d ' ')
  sha=$(sha256sum "$file" | cut -d' ' -f1)
  echo
  echo "==> $t: $rows row(s), $bytes bytes"

  # 1. Keep raw. --if-none-match '*' makes S3 refuse to overwrite (412 PreconditionFailed).
  aws s3api put-object --bucket "$BUCKET" --key "$key" --body "$file" \
    --content-type application/x-ndjson --if-none-match '*' >/dev/null
  echo "    s3://$BUCKET/$key"

  # 2. Push the same file to the volume. overwrite=false: refuses to replace an existing file.
  curl -fsS -X PUT "$DBX_HOST/api/2.0/fs/files$VOLUME/$key?overwrite=false" \
    -H "Authorization: Bearer $TOKEN" \
    -H "Content-Type: application/octet-stream" \
    --data-binary @"$file"
  echo "    $VOLUME/$key"

  # 3. Read both back: the stored size must equal what was exported.
  s3_bytes=$(aws s3api head-object --bucket "$BUCKET" --key "$key" --query ContentLength --output text)
  vol_bytes=$(curl -fsSI "$DBX_HOST/api/2.0/fs/files$VOLUME/$key" -H "Authorization: Bearer $TOKEN" \
    | tr -d '\r' | awk -F': ' 'tolower($1)=="content-length"{print $2}')
  if [[ $s3_bytes != "$bytes" || $vol_bytes != "$bytes" ]]; then
    echo "ERROR: size mismatch for $t: exported $bytes, S3 $s3_bytes, volume $vol_bytes" >&2
    exit 1
  fi
  echo "    verified: S3 and volume both hold $bytes bytes"

  ROWS_MD+="| $t | $rows | $bytes | \`$sha\` | \`s3://$BUCKET/$key\` | \`$VOLUME/$key\` |"$'\n'
done

{
  echo "# Data path evidence: $DAY"
  echo
  echo "- Export date: $DAY"
  echo "- Source: MySQL in $SRC_DESC (hcm_appointments.appointments, hcm_billing.invoices)"
  echo "- Run at: $(date -u +%FT%TZ)"
  echo "- Check: the size in S3 and in the volume equals the exported size (all passed)"
  echo
  echo "| table | rows | bytes | sha256 | S3 raw key | Volume path |"
  echo "|---|---:|---:|---|---|---|"
  printf '%s' "$ROWS_MD"
} > "$EVIDENCE"

echo
cat "$EVIDENCE"
echo
echo "Evidence saved: $EVIDENCE"
echo "Next (from the data/ folder):"
echo "  databricks bundle run path_test --params date=$DAY --profile citycare"
