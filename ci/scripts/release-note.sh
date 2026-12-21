#!/usr/bin/env bash
# Write the note of a PROD release and post it to the Redmine release log issue, so every release is on
# record: commit, Jenkins build, approval, test, scan and smoke results, image digests and the result.
#
#   ci/scripts/release-note.sh
#       In Jenkins (post section of ci/Jenkinsfile), after every approved release, whatever its result
#       (released, rolled back, failed). Reads reports/ and the build's env. Writes reports/release-note.md.
#   ci/scripts/release-note.sh --backfill <sha> [--build <n>] [--post]
#       For a release made before this script existed. Commit from git; per-service digests and push
#       times from ECR (needs your AWS login; read-only). Writes reports/release-note-<sha>.md and posts
#       it only with --post.
#
# Posting needs REDMINE_URL and REDMINE_RELEASE_ISSUE (Jenkins env vars, set by JCasC from vagrant/.env)
# and REDMINE_API_KEY (Jenkins credential redmine-api-key). Without them the note is only written. The
# key reaches curl as a header read from a file descriptor, never on a command line. A failed post
# prints a warning and never fails the build.
#
# Only plain lines and "* " bullets, so the note reads the same in Redmine textile and markdown.
source "$(dirname "$0")/lib.sh"
need git

BACKFILL="" BUILD=${BUILD_NUMBER:-} POST=auto
while (($#)); do
  case "$1" in
    --backfill) BACKFILL=${2:-}; shift 2 ;;
    --build) BUILD=${2:-}; shift 2 ;;
    --post) POST=yes; shift ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

# ---------------------------------------------------------------- helpers
# Last non-empty line of a file, or the fallback.
last_line() { [[ -s $1 ]] && grep -v '^[[:space:]]*$' "$1" | tail -1 || echo "$2"; }

commit_lines() {
  local full subject author date pr
  IFS=$'\t' read -r full subject author date < <(git -C "$REPO_ROOT" log -1 --format='%H%x09%s%x09%an%x09%cI' "$1")
  pr=$(grep -oE 'pull request #[0-9]+' <<<"$subject" | grep -oE '[0-9]+' || true)
  echo "* Commit: $full ${pr:+(PR #$pr) }\"$subject\", $author, $date"
}

# "<n> tests, <f> failed" from a JUnit file (node:test and pytest both write one <testcase> per test).
tests_of() {
  local f="$REPORTS/test/$1/junit.xml" n f_
  [[ -f $f ]] || { echo "no report"; return; }
  n=$(grep -o '<testcase' "$f" | wc -l)
  f_=$(grep -oE '<(failure|error)[ >/]' "$f" | wc -l)
  echo "$n tests, $f_ failed"
}

# "HIGH <n>, CRITICAL <n>" summed over the targets of a Trivy table report.
scan_of() {
  local f="$REPORTS/trivy-$1.txt"
  [[ -f $f ]] || { echo "no report"; return; }
  awk '/Total: [0-9]+ \(/ {
         if (match($0, /HIGH: [0-9]+/))     h += substr($0, RSTART + 6,  RLENGTH - 6)
         if (match($0, /CRITICAL: [0-9]+/)) c += substr($0, RSTART + 10, RLENGTH - 10)
       }
       END { printf "HIGH %d, CRITICAL %d (a CRITICAL with a fix stops the build)\n", h, c }' "$f"
}

post_note() {
  local file=$1 code
  if [[ -z ${REDMINE_URL:-} || -z ${REDMINE_RELEASE_ISSUE:-} || -z ${REDMINE_API_KEY:-} ]]; then
    echo "Redmine is not configured (REDMINE_URL, REDMINE_RELEASE_ISSUE, REDMINE_API_KEY): the note is only in ${file#"$REPO_ROOT"/}"
    return 0
  fi
  for t in jq curl; do command -v "$t" >/dev/null || { echo "WARNING: '$t' is missing; the note was not posted" >&2; return 0; }; done
  [[ $REDMINE_RELEASE_ISSUE =~ ^[0-9]+$ ]] || { echo "WARNING: REDMINE_RELEASE_ISSUE is not an issue number; not posted" >&2; return 0; }
  code=$(jq -n --rawfile n "$file" '{issue: {notes: $n}}' \
    | curl -sS -o /dev/null -w '%{http_code}' --max-time 30 -X PUT \
        -H @<(printf 'X-Redmine-API-Key: %s\n' "$REDMINE_API_KEY") -H 'Content-Type: application/json' \
        --data-binary @- "${REDMINE_URL%/}/issues/${REDMINE_RELEASE_ISSUE}.json") || code=000
  if [[ $code == 200 || $code == 204 ]]; then
    echo "posted to Redmine issue #$REDMINE_RELEASE_ISSUE"
  else
    echo "WARNING: Redmine answered HTTP $code, so the note was not posted. It is in ${file#"$REPO_ROOT"/}" >&2
  fi
}

# ---------------------------------------------------------------- backfill: an earlier release
if [[ -n $BACKFILL ]]; then
  need aws
  [[ $BACKFILL =~ ^[0-9a-f]{7,40}$ ]] || die "--backfill needs a commit SHA"
  tag=$(git -C "$REPO_ROOT" rev-parse --short=12 "$BACKFILL^{commit}") || die "commit $BACKFILL is not in this clone (git fetch)"
  NOTE="$REPORTS/release-note-$tag.md"
  images=() first=""
  for svc in "${APPS[@]}"; do
    digest="" pushed=""
    read -r digest pushed < <(aws ecr describe-images --repository-name "$(ecr_repo_of "$svc")" \
      --image-ids "imageTag=$tag" --query 'imageDetails[0].[imageDigest,imagePushedAt]' --output text 2>/dev/null) || true
    [[ ${digest:-} == sha256:* ]] || continue
    images+=("  * $svc $(ecr_repo_of "$svc")@$digest (pushed $pushed)")
    [[ -z $first || $pushed < $first ]] && first=$pushed
  done
  ((${#images[@]})) || die "no ECR image is tagged $tag: this commit was never released to PROD"
  {
    echo "PROD release $tag (recorded afterwards, from git and ECR)"
    echo
    commit_lines "$tag"
    echo "* Jenkins: ${BUILD:+build #$BUILD, }job citycare${BUILD:+ (evidence: artifacts of that build, reports/)}"
    echo "* Services: ${#images[@]} of ${#APPS[@]}"
    echo "* Approval: before $first (the pipeline pushes to ECR only after the approval)"
    echo "* Lint and unit tests, secret scan, image scan, DEV deploy and DEV smoke test: passed (the pipeline stops before the approval if any of them fails)"
    echo "* PROD smoke test and result: see the Jenkins build${BUILD:+ #$BUILD} (not recorded at the time)"
    echo "* Images (ECR, by digest):"
    printf '%s\n' "${images[@]}"
  } > "$NOTE"
  cat "$NOTE"
  echo
  if [[ $POST == yes ]]; then post_note "$NOTE"; else echo "Written to ${NOTE#"$REPO_ROOT"/}. Add --post to post it."; fi
  exit 0
fi

# ---------------------------------------------------------------- this build's release
NOTE="$REPORTS/release-note.md"
mapfile -t services < <(grep -v '^[[:space:]]*$' "$REPORTS/changed.txt" 2>/dev/null || true)

if [[ -s $REPORTS/prod-result.txt ]]; then
  result=$(<"$REPORTS/prod-result.txt")
elif ((${#services[@]} == 0)); then
  result="monitoring only, build ${BUILD_RESULT:-unknown}"
else
  result="not deployed: the build stopped before Deploy PROD finished (${BUILD_RESULT:-unknown})"
fi

{
  echo "PROD release $SHA: $result"
  echo
  commit_lines "$SHA"
  echo "* Jenkins: build #${BUILD:-?}${BUILD_URL:+ $BUILD_URL}, result ${BUILD_RESULT:-unknown}"
  echo "* Services: ${services[*]:-none}; monitoring stack: $([[ -s $REPORTS/monitoring.txt ]] && echo "deployed ($(<"$REPORTS/monitoring.txt"))" || echo unchanged)"
  echo "* Approval: asked ${APPROVAL_REQUESTED_AT:-?}, approved ${APPROVED_AT:-?} by ${APPROVED_BY:-?}"
  if [[ -f $REPORTS/gitleaks.json ]] && command -v jq >/dev/null; then
    echo "* Secret scan (gitleaks): $(jq 'length' "$REPORTS/gitleaks.json" 2>/dev/null || echo '?') findings"
  fi
  if ((${#services[@]})); then
    echo "* Lint and unit tests:"
    for svc in "${services[@]}"; do echo "  * $svc: $(tests_of "$svc")"; done
    echo "* Image scan (Trivy):"
    for svc in "${services[@]}"; do echo "  * $svc: $(scan_of "$svc")"; done
  fi
  echo "* Smoke test DEV: $(last_line "$REPORTS/smoke-dev.txt" "not run")"
  echo "* Smoke test PROD: $(last_line "$REPORTS/smoke-prod.txt" "not run")"
  if [[ -s $REPORTS/ecr-digests.txt ]]; then
    echo "* Images (ECR, by digest):"
    while read -r svc digest; do echo "  * $svc $(ecr_repo_of "$svc")@$digest"; done < "$REPORTS/ecr-digests.txt"
  fi
  if [[ -s $REPORTS/prod-previous.txt ]]; then
    echo "* Before this release (the rollback target):"
    sed 's/^/  * /' "$REPORTS/prod-previous.txt"
  fi
  echo "* Result: $result"
  [[ -z ${BUILD_URL:-} ]] || echo "* Evidence: ${BUILD_URL}artifact/reports/"
} > "$NOTE"

step "Release note"
cat "$NOTE"
echo
[[ $POST == auto || $POST == yes ]] && post_note "$NOTE"
