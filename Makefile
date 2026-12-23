# One command per PROD action (WBS 2.5.3, BR-02.2). Run from the repo root on the engineer PC
# (aws v2 + session-manager-plugin, kubectl, terraform). Only infra/terraform/prod is touched:
# the data volume, ECR images, buckets and SSM secrets (persistent/ and prod-secrets.sh) are kept.
#
#   make rebuild-prod    replace PROD completely and prove it: record, back up, destroy, server, application,
#                        monitoring, compare (the three drill steps below in one go). PROD is down meanwhile
#   make up-prod         bring PROD up from code: server, application (the images it ran last), monitoring
#   make up-prod-infra   only the server
#   make destroy-prod    delete the PROD server (data is kept on the persistent volume)
#   make drill-before    rebuild drill, step 1: record server, images and the test appointment; back up
#   make drill-rebuild   rebuild drill, step 2: START, destroy, up-prod, END. Run it again to continue
#   make drill-after     rebuild drill, step 3: compare, summary.md
#   make drill-rollback  DEV rollback drill in the Vagrant VM: broken release under synthetic traffic,
#                        rollout undo, summary.md (ci/scripts/rollback-drill.sh; DRILL_ARGS="--check" to dry-run)

PROD_TF := infra/terraform/prod
DRILL   := bash infra/scripts/prod-rebuild-drill.sh
# Windows' vagrant.exe from WSL, or vagrant on Windows/Linux.
VAGRANT ?= $(shell command -v vagrant 2>/dev/null || command -v vagrant.exe 2>/dev/null || echo vagrant)
DRILL_ARGS ?=

.PHONY: rebuild-prod up-prod up-prod-infra destroy-prod drill-before drill-rebuild drill-after drill-rollback

rebuild-prod:
	$(DRILL) before
	$(DRILL) rebuild
	$(DRILL) after

up-prod:
	bash infra/scripts/prod-up.sh

up-prod-infra:
	terraform -chdir=$(PROD_TF) apply

destroy-prod:
	terraform -chdir=$(PROD_TF) destroy

drill-before:
	$(DRILL) before

drill-rebuild:
	$(DRILL) rebuild

drill-after:
	$(DRILL) after

drill-rollback:
	"$(VAGRANT)" ssh -c 'cd /vagrant && bash ci/scripts/rollback-drill.sh $(DRILL_ARGS)'
