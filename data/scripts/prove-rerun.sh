#!/usr/bin/env bash
# Proves that a rerun changes nothing, and that the report can be rebuilt from raw (#661127, BR-08.5).
#
#   data/scripts/prove-rerun.sh YYYY-MM-DD              run that day once more and compare every table
#   data/scripts/prove-rerun.sh YYYY-MM-DD --rebuild    also DROP silver and gold, rebuild every reported
#                                                       day from the raw files, and compare again
#
# Compared before and after: row count and checksum of silver_appointments, silver_invoices and
# gold_daily_report. Report: reports/rerun-<time>.md. Exit 1 if anything differs.
# The dashboard is empty for a few minutes during --rebuild. Raw files and data_checks are never touched.
# Each run uses the Free Edition daily quota: do not repeat it needlessly.
#
# Needs: databricks CLI (logged in), jq. Env: PROFILE (citycare), SCHEMA (citycare).
set -euo pipefail
usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
[[ ${1:-} =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { usage; exit 2; }
DAY=$1
REBUILD=""
case "${2:-}" in "") ;; --rebuild) REBUILD=1 ;; *) die "unknown option: $2" ;; esac
cd "$(dirname "$0")/.."
PROFILE=${PROFILE:-citycare}
SCHEMA=${SCHEMA:-citycare}
[[ $SCHEMA == citycare || $SCHEMA == citycare_test ]] || die "unknown schema $SCHEMA"
DB=workspace.$SCHEMA
TABLES=(silver_appointments silver_invoices gold_daily_report)
mkdir -p ../reports
REPORT=../reports/rerun-$(date +%Y%m%d-%H%M%S).md

sql() { databricks experimental aitools tools query --profile "$PROFILE" --output json "$1"; }
# One line per table: name, rows, checksum over every column of every row (the row order does not matter).
state() {
  local q="" t
  for t in "${TABLES[@]}"; do
    q+="${q:+ UNION ALL }SELECT '$t' AS t, count(*) AS n, coalesce(sum(CAST(xxhash64(to_json(struct(*))) AS DECIMAL(38,0))), 0) AS h FROM $DB.$t"
  done
  sql "$q ORDER BY t" | jq -er '.[] | "\(.t) \(.n) \(.h)"'
}
run_day() {
  echo "==> daily_report $1"
  databricks bundle run daily_report --profile "$PROFILE" --params "date=$1,schema=$SCHEMA,allow_empty_reason=${2:-}" \
    || die "the run for $1 failed; nothing is proven"
}
FAILED=0
compare() { # <title> <before> <after>
  local t n1 h1 n2 h2 r
  { echo; echo "## $1"; echo; echo "| Table | Rows before | Rows after | Checksum before | Checksum after | Result |"; echo "|---|---:|---:|---|---|---|"; } >> "$REPORT"
  while read -r t n1 h1 _ n2 h2; do
    r=identical
    [[ $n1 == "$n2" && $h1 == "$h2" ]] || { r=DIFFERENT; FAILED=1; }
    echo "| $t | $n1 | $n2 | \`$h1\` | \`$h2\` | $r |" >> "$REPORT"
    echo "$t: $n1 -> $n2 rows: $r"
  done < <(paste -d ' ' <(printf '%s\n' "$2") <(printf '%s\n' "$3"))
}

{ echo "# Rerun proof ($SCHEMA, $(date '+%F %T'))"; echo; echo "From \`data/scripts/prove-rerun.sh $*\`."; } > "$REPORT"
before=$(state) || die "could not read the tables: has $DAY been reported?"
run_day "$DAY"
after=$(state)
compare "The same day again: $DAY" "$before" "$after"

if [[ -n $REBUILD ]]; then
  # Every day in gold, oldest first. An empty day that was allowed keeps its reason.
  mapfile -t days < <(sql "SELECT DISTINCT CAST(report_date AS STRING) AS d FROM $DB.gold_daily_report ORDER BY d" | jq -r '.[].d')
  ((${#days[@]})) || die "gold has no days to rebuild"
  echo "==> dropping silver and gold, rebuilding ${#days[@]} day(s) from raw"
  for t in "${TABLES[@]}"; do sql "DROP TABLE $DB.$t" >/dev/null; done
  for d in "${days[@]}"; do run_day "$d" "rebuild from raw"; done
  rebuilt=$(state)
  compare "Silver and gold dropped and rebuilt from raw (${#days[@]} day(s): ${days[*]})" "$after" "$rebuilt"
fi
echo "Report: reports/$(basename "$REPORT")"
exit "$FAILED"
