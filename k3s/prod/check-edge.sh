#!/usr/bin/env bash
# The way into PROD from outside: security group review, SSM-only admin access, CORS (#661121, WBS 4.2.3).
# Read-only, from the engineer PC (AWS CLI and curl; no tunnel needed).
#
#   k3s/prod/check-edge.sh
#
#   1. security group   inbound only TCP 80 and 443 (Traefik), from allowed_ingress_cidrs; no SSH (22), no
#                       Kubernetes API (6443), nothing else
#   2. instance         no SSH key pair, IMDSv2 required, an instance profile (role), SSM agent online
#   3. ports            from this PC: 22 and 6443 do not answer, 80 does
#   4. CORS             /api/health with "Origin: https://evil.example" (GET and preflight): no
#                       Access-Control-Allow-Origin; the same request without Origin still answers 200
#
# Report: reports/edge-<time>.md (copy it into Docs/edge-security.md). Exit 1 if a check fails.
# Env: TRAINEE_ID, AWS_REGION, ... (lib/access.sh).
set -euo pipefail
SELF=$(realpath "$0")
cd "$(dirname "$0")"
# shellcheck source=lib/access.sh
source lib/access.sh

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }
usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$SELF"; }
case "${1:-}" in
  "") ;;
  -h | --help) usage; exit 0 ;;
  *) die "unknown argument: $1 (see --help)" ;;
esac
for tool in curl jq; do command -v "$tool" >/dev/null || die "'$tool' is not installed"; done

REPORTS=$(cd ../.. && pwd)/reports
mkdir -p "$REPORTS"
ID=$(date +%Y%m%d-%H%M%S)
REPORT="$REPORTS/edge-$ID.md"
ROWS=()
FAILED=0
row() { # <area> <check> <expected> <actual>
  local r=PASS
  [[ $3 == "$4" ]] || { r=FAIL; FAILED=$((FAILED + 1)); }
  ROWS+=("| $1 | $2 | \`$3\` | \`$4\` | $r |")
  printf '%-9s %-58s %-24s %-24s %s\n' "$1" "$2" "$3" "$4" "$r"
}

step "PROD"
prod_resolve
IP=$(prod_public_ip)
[[ $IP =~ ^[0-9.]+$ ]] || die "no public IP for $INSTANCE_ID (is it running?)"
echo "public IP $IP"

# ---------------------------------------------------------------- 1. security group
step "1. Security group"
inst=$(aws ec2 describe-instances --instance-ids "$INSTANCE_ID" --query 'Reservations[0].Instances[0]' --output json)
sg_ids=$(jq -r '[.SecurityGroups[].GroupId] | join(" ")' <<<"$inst")
# One line per rule and source: "<protocol> <from>-<to> <cidr or group>"
rules=$(aws ec2 describe-security-groups --group-ids $sg_ids --output json | jq -r '
  .SecurityGroups[].IpPermissions[] | . as $r
  | ([.IpRanges[].CidrIp] + [.Ipv6Ranges[].CidrIpv6] + [.UserIdGroupPairs[].GroupId] + [.PrefixListIds[].PrefixListId])[]
  | "\($r.IpProtocol) \($r.FromPort // "all")-\($r.ToPort // "all") \(.)"' | sort)
printf '%s\n' "$rules" | sed 's/^/  inbound: /'
ports=$(awk '{ print $1 "/" $2 }' <<<"$rules" | sort -u | paste -sd' ')
row sg "security groups on the instance" "1" "$(wc -w <<<"$sg_ids" | tr -d ' ')"
row sg "inbound ports" "tcp/443-443 tcp/80-80" "${ports:-none}"
# covers <port>: "yes" if a rule lets that TCP port in (all traffic, or a range that holds it)
covers() {
  awk -v p="$1" '{ split($2, r, "-") } $1 == "-1" || ($1 == "tcp" && r[1] <= p && p <= r[2]) { f = 1 }
                 END { print f ? "yes" : "no" }' <<<"$rules"
}
row sg "SSH (22) allowed in" "no" "$(covers 22)"
row sg "Kubernetes API (6443) allowed in" "no" "$(covers 6443)"
sources=$(awk '{ print $3 }' <<<"$rules" | sort -u | paste -sd' ')
echo "  sources: $sources (allowed_ingress_cidrs in infra/terraform/prod/terraform.tfvars)"

# ---------------------------------------------------------------- 2. instance
step "2. Instance"
row instance "SSH key pair" "none" "$(jq -r '.KeyName // "none"' <<<"$inst")"
row instance "IMDSv2 required (HttpTokens)" "required" "$(jq -r '.MetadataOptions.HttpTokens' <<<"$inst")"
row instance "instance profile (role) attached" "yes" "$(jq -r 'if .IamInstanceProfile.Arn then "yes" else "no" end' <<<"$inst")"
row instance "SSM agent" "Online" "$(aws ssm describe-instance-information \
  --filters "Key=InstanceIds,Values=$INSTANCE_ID" --query 'InstanceInformationList[0].PingStatus' --output text)"

# ---------------------------------------------------------------- 3. ports
step "3. Ports from this PC"
port_state() { if timeout 4 bash -c "exec 3<>/dev/tcp/$IP/$1" 2>/dev/null; then echo open; else echo closed; fi; }
row ports "22 (SSH)" closed "$(port_state 22)"
row ports "6443 (Kubernetes API)" closed "$(port_state 6443)"
row ports "80 (HTTP, Traefik)" open "$(port_state 80)"

# ---------------------------------------------------------------- 4. CORS
step "4. CORS on /api/health"
# acao <curl args...>: the Access-Control-Allow-Origin header, or "none"
acao() {
  curl -s -o /dev/null -D - --max-time 10 "$@" | tr -d '\r' \
    | awk -F': ' 'tolower($1) == "access-control-allow-origin" { print $2; found = 1 } END { if (!found) print "none" }'
}
url="http://$IP/api/health"
row cors "GET from https://evil.example: Allow-Origin" none "$(acao -H 'Origin: https://evil.example' "$url")"
row cors "preflight from https://evil.example: Allow-Origin" none \
  "$(acao -X OPTIONS -H 'Origin: https://evil.example' -H 'Access-Control-Request-Method: POST' "$url")"
row cors "GET from another sslip.io site: Allow-Origin" none "$(acao -H "Origin: http://evil.$IP.sslip.io" "$url")"
row cors "same-origin GET (no Origin): status" 200 "$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$url" || true)"

# ---------------------------------------------------------------- report
{
  echo "# Edge security check $ID (PROD, $IP)"
  echo
  echo "From \`k3s/prod/check-edge.sh\`. $((${#ROWS[@]} - FAILED)) of ${#ROWS[@]} checks passed."
  echo
  echo "| Area | Check | Expected | Actual | Result |"
  echo "|---|---|---|---|---|"
  printf '%s\n' "${ROWS[@]}"
  echo
  echo "Inbound rules:"
  echo
  printf '%s\n' "$rules" | sed 's/^/    /'
} > "$REPORT"

step "Done: $((${#ROWS[@]} - FAILED)) of ${#ROWS[@]} checks passed"
echo "Report: $REPORT"
((FAILED == 0))
