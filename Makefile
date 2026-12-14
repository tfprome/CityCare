# One command per PROD action (WBS 2.5.3, BR-02.2). Run from the repo root on the engineer PC
# (aws v2 + session-manager-plugin, kubectl, terraform). Only infra/terraform/prod is touched:
# the data volume, ECR images, buckets and SSM secrets (persistent/ and prod-secrets.sh) are kept.
#
#   make up-prod         build the PROD server from code
#   make destroy-prod    delete the PROD server (data is kept on the persistent volume)
#   make drill-before    rebuild drill, step 1: record server, images and the test appointment
#   make drill-rebuild   rebuild drill, step 2: START, destroy + apply, wait for the node
#   make drill-after     rebuild drill, step 4 (after Jenkins BUILD_ALL): END, compare, summary.md

PROD_TF := infra/terraform/prod
DRILL   := bash infra/scripts/prod-rebuild-drill.sh

.PHONY: up-prod destroy-prod drill-before drill-rebuild drill-after

up-prod:
	terraform -chdir=$(PROD_TF) apply
	@echo "PROD server is up. Deploy the app: Jenkins job citycare with BUILD_ALL=true (same images as before),"
	@echo "or by hand: k3s/prod/deploy.sh --tag <sha>"

destroy-prod:
	terraform -chdir=$(PROD_TF) destroy

drill-before:
	$(DRILL) before

drill-rebuild:
	$(DRILL) rebuild

drill-after:
	$(DRILL) after
