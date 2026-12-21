#!/usr/bin/env bash
# Release the approved images to PROD, smoke-test PROD, and roll back on any failure.
#
#   SMOKE_USER=... SMOKE_PASSWORD=... ci/scripts/deploy-prod.sh [<service> ...]
#                                              default: the services in reports/changed.txt
#
# Jenkins runs as the CI role (aws_ci_role in lib.sh). The trainee permissions boundary gives roles no
# ssm:StartSession, so Jenkins never talks to the PROD k3s API itself: the work runs ON the node through
# SSM Run Command (prod_on_node in lib.sh, k3s/prod/node-run.sh).
# 1. "release" on the node: remembers the image each service runs now (copied here as
#    reports/prod-previous.txt), runs k3s/prod/deploy.sh --tag <sha> --only <services> (secrets from SSM
#    with the node role, manifests re-applied, the ECR digest of <sha>; every other service keeps its
#    image), and puts the remembered images back itself if that fails (no downtime: maxUnavailable 0).
# 2. Smoke test from here through the public URL http://<node IP>, the way a user comes in. The Jenkins
#    VM's public IP (the same as the PC's) must be in allowed_ingress_cidrs (infra/terraform/prod).
# 3. If the smoke test fails: "rollback" on the node, then fail the build.
#
# Needs: the Jenkins credential aws-citycare (key of trainee-<id>-citycare-user-ci), aws, git, curl.
# The images must already be in ECR (ci/scripts/push-ecr.sh).
source "$(dirname "$0")/lib.sh"
need aws git curl

PREVIOUS="$REPORTS/prod-previous.txt"
# The outcome, one line, for the release note (ci/scripts/release-note.sh).
result() { echo "$*" > "$REPORTS/prod-result.txt"; }
rm -f "$REPORTS/prod-result.txt"

load_services "$@"; list=("${LIST[@]}")
((${#list[@]})) || { echo "nothing to deploy"; exit 0; }
only=$(IFS=,; echo "${list[*]}")

step "AWS and the PROD node"
aws_ci_role || die "no AWS credentials (Jenkins credential aws-citycare)"
ci_prod_instance
CI_RUN=$(ci_run_id)

# ---------------------------------------------------------------- release
step "Deploy $SHA to PROD: $only (on the node, run $CI_RUN)"
rc=0
prod_on_node release --tag "$SHA" --only "$only" --run "$CI_RUN" || rc=$?
rm -f "$PREVIOUS"
aws s3 cp --only-show-errors "$CI_S3/runs/$CI_RUN/prod-previous.txt" "$PREVIOUS" 2>/dev/null \
  || echo "(the node left no prod-previous.txt)"
if ((rc != 0)); then
  result "deploy failed on the node; the earlier images were put back"
  die "the PROD deploy failed; the earlier images were put back (see the node output above)"
fi

# ---------------------------------------------------------------- smoke test
if ! SMOKE_ENV=prod bash "$REPO_ROOT/ci/scripts/smoke-test.sh" "http://$PROD_IP"; then
  if prod_on_node rollback --run "$CI_RUN"; then result "PROD smoke test failed; rolled back"
  else result "PROD smoke test failed; the rollback did not finish, check PROD by hand"; fi
  die "the PROD smoke test failed; the earlier images were put back"
fi

result "released"
step "Released to PROD: http://$PROD_IP"
cat "$REPORTS/ecr-digests.txt" 2>/dev/null || true
