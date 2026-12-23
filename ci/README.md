# CityCare CI/CD: Jenkins pipeline

`ci/Jenkinsfile` takes one commit on `main` through DEV to PROD:

1. It builds and scans only the services that changed.
2. It deploys them to DEV and smoke-tests them there.
3. It waits for **your approval**.
4. It sends **the same image** to ECR and PROD.

A failed rollout or smoke test puts the earlier images back.

The Jenkinsfile only sets the order of the stages. Each step is a script in `ci/scripts/` that you can also run by hand from the repo root.

## Stages

| # | Stage | Script | What it proves | Must-have |
|---|---|---|---|---|
| 1 | Changes | `changed-services.sh` | Lists the services changed since the last successful build. A change to one service releases only that service. It lists all 7 and asks for a full DEV deploy when DEV does not exist or is incomplete, when a `k3s/dev` manifest or script changed, or on the first build. | 4 |
| 2 | Secret scan | `secret-scan.sh` | gitleaks checks the new commits on every build. Any finding stops the release. | 7 |
| 3 | Lint & unit test | `test.sh` | Lints and unit-tests each changed service in its Dockerfile's `test` stage: ESLint + `node:test` (Node services), ruff + pytest (notification-service). Any failure stops the release before the build. The runtime image holds no tests or dev dependencies. The frontend is covered by the smoke test only. | 4 |
| 4 | Build | `build.sh` | Builds `citycare-hcm-<svc>:<sha>`. This is the **only** build. | 4 |
| 5 | Image scan | `image-scan.sh` | Trivy fails the build on a CRITICAL vulnerability that has a fix. HIGH findings are reported. | 4, 7 |
| 6 | Deploy DEV | `deploy-dev.sh` | Normally: copies the image into k3s, then runs `kubectl set image` and waits for the rollout. Full deploy (see row 1): deletes DEV (`k3s/dev/destroy.sh -y`, DEV data included), then runs `k3s/dev/deploy.sh` with these images: new namespace, secrets, databases and apps. A failed image rollout is undone; a failed full deploy is retried by the next build. | 1, 4 |
| 7 | Smoke test DEV | `smoke-test.sh` | Read-only API checks through nginx and the gateway: `/health`, `/api/health`, login, then one call per service (auth, appointment, patient, billing, notification), and that a missing or forged token gets 401 and `/api/internal/*` gets 404. A failure puts the DEV images back. | 4, 7 |
| 8 | Approve PROD | Jenkins `input` | The **only manual step**. Abort it and nothing goes to ECR or PROD. It waits up to 8 hours. | 4 |
| 9 | Push to ECR | `push-ecr.sh` | Pushes the same image under the same SHA tag. The repos are immutable. | 4 |
| 10 | Deploy PROD | `deploy-prod.sh` | Runs `k3s/prod/deploy.sh --tag <sha> --only <services>` **on the PROD node** through SSM Run Command (`k3s/prod/node-run.sh`), then the same smoke test through the public URL. A failure puts the earlier images back. See [AWS access](#aws-access-the-ci-role). | 4 |
| 7b, 11 | Monitoring DEV, Monitoring PROD | `check-monitoring.sh`, then `k3s/monitoring/deploy.sh dev`, or `monitoring-prod.sh` (the same script for `prod`, run on the node) | *Monitoring DEV* first checks and unit-tests the alert and SLO rules with promtool (`k3s/monitoring/rules/`, `rules/tests/`); a broken rule stops the build before DEV and the approval. Only when `changed-services.sh` writes `reports/monitoring.txt`: a file under `k3s/monitoring` changed (not README), the `monitoring` namespace is missing in DEV, or there is no base. DEV runs before the approval, PROD after it (and after Deploy PROD). See `k3s/monitoring/README.md`. | 5 |

When no service changed (docs, Terraform, `k3s/`, `ci/`), only stages 1–2 run, plus the monitoring stages and the approval when `k3s/monitoring` changed. The build is still green: there is nothing to release.

Reports (`reports/`) are archived on each build page: `changed.txt`, `gitleaks.json`, `test/<svc>/` (lint output, `junit.xml`; the test results also show on the build page), `trivy-<svc>.txt`, `smoke-dev.txt`, `smoke-prod.txt`, `monitoring-rules.txt`, `ecr-digests.txt`, and the earlier and new images.

## The same build in DEV and PROD

The image is built once in stage 4. DEV runs it as `citycare-hcm-<svc>:<sha>`. Stage 9 pushes **that** image to ECR under the same `<sha>`, and PROD runs it by digest (`…-ecr-<svc>@sha256:…`). To check:

```bash
kubectl -n citycare-dev  get deploy <svc> -o jsonpath='{..image}'     # citycare-hcm-<svc>:<sha>
aws ecr describe-images --repository-name trainee-30256-citycare-ecr-<svc> --image-ids imageTag=<sha> --query 'imageDetails[0].imageDigest'
KUBECONFIG=~/.kube/citycare-prod.yaml kubectl -n citycare-prod get deploy <svc> -o jsonpath='{..image}'   # same digest
```

## Credentials

They live only in the Jenkins credential store, never in git, the Jenkinsfile or a log.

**Do not add them in the Jenkins UI.** JCasC re-applies its configuration on every Jenkins start (each `vagrant up`) and replaces the credential store, so a credential added by hand is gone after the next restart. All of them come from `vagrant/.env`, which the `Vagrantfile` reads; to set or rotate one:

```powershell
Copy-Item vagrant/.env.example vagrant/.env   # first time only; git ignores vagrant/.env
notepad vagrant/.env                          # fill in the values
vagrant provision --provision-with jenkins    # or `vagrant up` for a new VM
```

A value given once is kept in the VM (`/var/lib/jenkins/casc-secrets`), so later `vagrant up` runs keep it. A variable set in the shell (`$env:NAME`) overrides the file. The project folder is synced into the VM at `/vagrant`, so `vagrant/.env` can be read from inside the DEV VM, the same as the root `.env`.

| ID | Type | What | Variables in `vagrant/.env` | Used in |
|---|---|---|---|---|
| `k3s-dev-kubeconfig` | file | kubeconfig of the DEV k3s | none (always created) | stages 1, 6–7 |
| `github` | username/password | Read access to the repo | `GITHUB_USER`, `GITHUB_TOKEN` | job checkout |
| `citycare-dev-smoke-user` | username/password | Smoke-test login, e.g. `admin@hcm.local` | `CITYCARE_SMOKE_PASSWORD` (`CITYCARE_SMOKE_USER` optional) | stages 7, 10 |
| `redmine-api-key` | secret text | Redmine API key, for the [release log](#release-log). The URL and the issue number come from the Jenkins env vars `REDMINE_URL` and `REDMINE_RELEASE_ISSUE` | `CITYCARE_REDMINE_API_KEY` (and `CITYCARE_REDMINE_URL`, `CITYCARE_REDMINE_RELEASE_ISSUE`) | post section |
| `aws-citycare` | username/password | Access key of the IAM user **`trainee-30256-citycare-user-ci`**, never a personal key. It can only assume the CI role (see [AWS access](#aws-access-the-ci-role)). | `CITYCARE_AWS_ACCESS_KEY_ID`, `CITYCARE_AWS_SECRET_ACCESS_KEY` | stages 4 (reuse from ECR), 9–11 |

PROD runs the same demo users as DEV (`seed.js`), so one smoke login serves both.

## Release log

Every approved PROD release gets a note on one Redmine issue, the **PROD release log**. Rolled-back and failed releases get one too. `ci/scripts/release-note.sh` runs in the `post` section of the Jenkinsfile whenever the approval was given. It writes `reports/release-note.md` (archived with the build) and posts it through the Redmine REST API.

The note holds:
- the commit (and PR);
- the Jenkins build and its link;
- the services;
- who approved and when (the Approve PROD stage records both);
- lint and unit test counts per service;
- gitleaks findings;
- Trivy HIGH/CRITICAL per service;
- the DEV and PROD smoke results;
- the image digests;
- the images it replaced (the rollback target);
- the result (`reports/prod-result.txt` from `deploy-prod.sh`).

Posting never fails the build. Without the credential, or when Redmine can't be reached, the note stays in the build's artifacts and the log says so.

**Setup:**
1. Create the issue.
2. Get your API key (Redmine → My account → API access key; the REST API must be enabled).
3. Set `CITYCARE_REDMINE_URL`, `CITYCARE_REDMINE_RELEASE_ISSUE` and `CITYCARE_REDMINE_API_KEY` in `vagrant/.env`.
4. Run `vagrant provision --provision-with jenkins`.
5. Check that the VM reaches Redmine: `vagrant ssh -c 'curl -sI <url>'`.

**Releases from before the release log:**
```bash
ci/scripts/release-note.sh --backfill <sha> [--build <n>] [--post]
```
This reads the commit from git and the per-service digests and push times from ECR (your AWS login, read-only), then writes `reports/release-note-<sha>.md`. The push time bounds the approval: images are pushed only after it. Add the Jenkins build number from the job history.

## AWS access: the CI role

Jenkins never uses a personal key. Two IAM objects in `infra/terraform/persistent/iam-ci.tf` handle it. Both have the trainee permissions boundary and the five tags:

| | Can do |
|---|---|
| user `trainee-30256-citycare-user-ci` | Only `sts:AssumeRole` on the CI role. Its access key is the credential `aws-citycare`. |
| role `trainee-30256-citycare-role-ci` | Trusted by the CI user **only**: your own user cannot assume it. ECR push and pull on the 7 CityCare repos. `ssm:SendCommand` with `AWS-RunShellScript` on instances tagged `Owner=trainee-30256`, `Project=citycare`, and reading the command status. `ec2:DescribeInstances`. S3 under `s3://trainee-30256-citycare-s3-backup1/ci/` only. **No** SSM parameters, no other bucket, no IAM. |

`ci/scripts/lib.sh` (`aws_ci_role`) swaps the key for the role's temporary keys (1 hour) at the start of every AWS step. The log shows both who holds the key and the role session:
```
AWS key of: arn:aws:iam::<account>:user/trainee-30256-citycare-user-ci
AWS as arn:aws:sts::<account>:assumed-role/trainee-30256-citycare-role-ci/jenkins-citycare-<n>
```
The "AWS as" line alone does not prove which key Jenkins holds: it looks the same for any user the role trusts. In Jenkins, a key that is not the CI user's stops the build at once, and so does a failed assume. By hand, the role refuses your own user, so the scripts warn and go on with your credentials.

To check from your PC that Jenkins really uses the CI user's key: `aws iam get-access-key-last-used --access-key-id <CI key id>` shows the time of the last build and service `sts`. CloudTrail's `AssumeRole` events show `userIdentity.arn = …user/trainee-30256-citycare-user-ci`.

**Why PROD is deployed with Run Command.** The boundary gives roles no `ssm:StartSession`, so the role cannot open the SSM tunnel to the k3s API. It may run `AWS-RunShellScript` on our own instance. So `deploy-prod.sh` and `monitoring-prod.sh` do the following (`prod_on_node` in `lib.sh`):
1. Upload this commit's `k3s/prod` and `k3s/monitoring` (`git archive`) to `s3://…backup1/ci/bundles/<run>.tar.gz`.
2. Send `AWS-RunShellScript` to the node: download the bundle, then run `k3s/prod/node-run.sh release|rollback|monitoring`.
3. Wait for it, and print the node's output from `s3://…backup1/ci/output/<run>/`. A copy goes to `reports/prod-node/`.

On the node, `deploy.sh` runs in node mode (`CITYCARE_ON_NODE=1`, `k3s/prod/lib/access.sh`):
- kubectl uses the local k3s.
- The secrets come from SSM with the **node** role.
- Nothing secret is ever in the command text, which SSM keeps.

`node-run.sh release` records the running images (`reports/prod-previous.txt` comes from `s3://…backup1/ci/runs/<run>/`) and rolls back on the node if the deploy fails. The smoke test runs from Jenkins against `http://<node public IP>`. If it fails, `node-run.sh rollback` runs.

Old files under `ci/` expire after 14 days (backup bucket lifecycle).

**Changing the key:**
1. Run `aws iam create-access-key --user-name trainee-30256-citycare-user-ci`.
2. Put the key in `vagrant/.env` (`CITYCARE_AWS_*`).
3. Run `vagrant provision --provision-with jenkins`.
4. Delete the old key with `aws iam delete-access-key`.

## Needed on the Jenkins VM (to be provisioned later)

Vagrant provisioning for these is not done yet. Until it is, stages 1–8 work, and stage 9 stops with a message naming what's missing.

- **AWS CLI v2**. No Session Manager plugin and no PROD kubeconfig: Jenkins never opens a tunnel to PROD.
- The Jenkins VM's public IP (the same as your PC's) in `allowed_ingress_cidrs` (`infra/terraform/prod/terraform.tfvars`), for the PROD smoke test.
- The Jenkins credential **`aws-citycare`**: set its env vars and provision, as above.
- The job itself. The plan is to create it as code with `job-dsl` in JCasC. Until then, create it by hand:
  *New Item* → name `citycare`, type **Pipeline** → *Pipeline script from SCM* → Git `https://github.com/tfprome/CityCare.git`, credentials `github`, branch `*/main`, script path `ci/Jenkinsfile`. Polling (`H/2 * * * *`) comes from the Jenkinsfile after the first run.

Already provided by `vagrant/provision/`: Docker (the `jenkins` user is in the `docker` group), k3s and `kubectl`, Trivy, gitleaks, and the sudoers rule for `k3s ctr images import -`.

## First run

1. Nothing to do for DEV: the first build sees that `citycare-dev` does not exist, builds all 7 services and creates DEV itself.
2. PROD must exist: Terraform `prod/` applied, and the SSM secrets present (`infra/scripts/prod-secrets.sh`).
3. Run the job with **`BUILD_ALL=true`**. All 7 services are built, pushed and deployed to PROD at one SHA. After that, normal commits release only what changed.

**After a PROD rebuild** nothing is needed here: `make rebuild-prod` (or `make up-prod`) deploys the images PROD ran before. `BUILD_ALL=true` also works, but releases `main` to every service. A SHA that is already in ECR is not built again. `build.sh` pulls it from ECR by digest, and `push-ecr.sh` skips it, so DEV and PROD both run the exact image that ECR holds for that SHA. The same happens on a new DEV VM. That needs the `aws-citycare` credential in the Build stage; without it, `build.sh` builds everything and warns that DEV may differ from PROD. The timed drill is described in `infra/terraform/README.md`.

## Everyday use

- **Release:** merge to `main`. Within 2 minutes the job starts. Check DEV, then click **Release to PROD** on the build page.
- **Don't release:** click **Abort** at the approval. DEV keeps the new version and PROD keeps the old one. The next successful build includes these changes again.
- **Roll back PROD by hand** (no downtime: `maxUnavailable: 0`):
  ```bash
  KUBECONFIG=~/.kube/citycare-prod.yaml kubectl -n citycare-prod rollout undo deployment/<svc>
  # or a chosen earlier commit:
  k3s/prod/deploy.sh --tag <older sha> --only <svc>
  ```
- **Run one step by hand** (repo root):
  ```bash
  ci/scripts/test.sh auth-service notification-service     # lint + unit tests, in Docker
  ci/scripts/build.sh auth-service
  ci/scripts/image-scan.sh auth-service
  SMOKE_USER=... SMOKE_PASSWORD=... ci/scripts/smoke-test.sh http://192.168.56.50
  ```
  Inside a service, without Docker: `npm ci && npm run lint && npm test` (Node), or
  `pip install -r requirements-dev.txt && ruff check . && pytest` (notification-service).

## Rollback drill (DEV)

`ci/scripts/rollback-drill.sh` proves that a bad release is rolled back without failed requests (WBS 3.2.5).
New to it? Read the step-by-step guide [Docs/rollback-drill.md](../Docs/rollback-drill.md).
To roll back a bad release through the real pipeline (DEV and PROD), measured with `ci/scripts/probe.sh` and
`ci/scripts/release-snapshot.sh`, follow [Docs/rollback-pipeline-drill.md](../Docs/rollback-pipeline-drill.md) (#660905).
It runs in the DEV VM:
1. It starts read-only synthetic traffic: `GET /api/appointments` and `GET /api/doctors`, about 3 to 5 a second, through Traefik and the gateway.
2. It releases an image of appointment-service that exits at start.
3. It waits until `rollout status` times out, then runs `kubectl rollout undo` at once. The broken pod is recorded during the wait.
4. It records:
   - the error rate of the synthetic requests, overall and during the bad release
   - the rollback time and the time to recover
   - the Deployment image, the k3s digest and the Docker image ID before, during the failed release, and after

```bash
make drill-rollback                         # from WSL or Windows; same as:
vagrant ssh -c 'cd /vagrant && bash ci/scripts/rollback-drill.sh'
make drill-rollback DRILL_ARGS=--check      # preflight and image IDs only, changes nothing
```

**Evidence:** `reports/rollback-drill/<run id>/summary.md`. It has PASS/FAIL, a timeline, an error-rate table and an image table, ready to paste into Redmine. Next to it are the raw `traffic.log`, `before.txt`, `failed.txt`, `after.txt` and `events.txt`.

**Options:** `--service <name>` breaks another Deployment, and `ROLLOUT_TIMEOUT` sets the detection time in seconds (default 90). The login defaults to the DEV admin, and `SMOKE_PASSWORD` is asked for when it is not set.

**Safety:**
- Only the chosen Deployment changes, for about 3 minutes. If the drill stops half way, a trap puts the earlier image back.
- The broken image is deleted afterwards.
- The drill does not call `deploy-dev.sh`, which can decide on a full DEV deploy.

## Known limitations

- **A full DEV deploy resets DEV:** its databases and secrets are created new (the seed users come back). It happens on the first build, when DEV is missing or incomplete, and when a `k3s/dev` manifest or script changes; those builds also rebuild all 7 services. A commit to one service only replaces that service. PROD manifests are re-applied on every release by `k3s/prod/deploy.sh`.
- **Unit tests cover logic without databases:** auth, errors, health, routing, slots, invoice totals and notification handling. Database queries are covered by the DEV smoke test, not by unit tests ([ARD-009](../Docs/ard/ARD-009-testing-in-the-pipeline.md)).
- **Releases run one at a time:** the approval step holds Jenkins' single executor until you answer, or for up to 8 hours.
- **First release of a service:** there is no earlier image to roll back to.
- **MFA:** if the account requires MFA for API calls, stages 9–10 are refused and print the AWS error.
