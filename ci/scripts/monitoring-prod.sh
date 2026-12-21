#!/usr/bin/env bash
# Deploy the monitoring stack to PROD: k3s/monitoring/deploy.sh prod, run ON the node through SSM Run
# Command, like ci/scripts/deploy-prod.sh (Jenkins' CI role may not open an SSM tunnel). The node reads
# the Grafana password from SSM with its own role.
#
#   ci/scripts/monitoring-prod.sh
#
# Needs: the Jenkins credential aws-citycare (key of trainee-<id>-citycare-user-ci), aws, git.
source "$(dirname "$0")/lib.sh"
need aws git

step "AWS and the PROD node"
aws_ci_role || die "no AWS credentials (Jenkins credential aws-citycare)"
ci_prod_instance
CI_RUN="$(ci_run_id)-monitoring"

step "Monitoring stack on PROD (on the node, run $CI_RUN)"
prod_on_node monitoring --run "$CI_RUN" || die "the PROD monitoring deploy failed (see the node output above)"
