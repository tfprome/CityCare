# Rolling back a bad release through the pipeline (#660905)

This is the runbook for Redmine **#660905 "Roll back a bad release without downtime"**. It ships deliberately
bad versions of appointment-service **through the normal pipeline** (a PR merged to `main` → Jenkins), shows
that the pipeline rolls them back, and measures it with a probe that runs the whole time.

It is different from the [DEV rollback drill](rollback-drill.md) (`make drill-rollback`). That one is a
script that breaks DEV by hand. This one uses the real release path, and it reaches PROD.

---

## 1. What we prove, and how

The rollback code already exists. This test runs it once, for real, and measures it:

| Where | Code | What it does on a failure |
|---|---|---|
| DEV | `ci/scripts/deploy-dev.sh` | It saves the running images in `reports/dev-previous.txt`. If the rollout or the DEV smoke test fails, it puts them back. |
| PROD | `ci/scripts/deploy-prod.sh` | It saves the running images in `reports/prod-previous.txt`. If `k3s/prod/deploy.sh` or the PROD smoke test fails, it puts them back. |
| Both | `maxUnavailable: 0` in the manifests | The old pod keeps serving until a new pod is **Ready**. |

The pipeline always goes **DEV first, then PROD**. A version that is broken everywhere is stopped in DEV and
never reaches PROD. So the test has **two runs**:

| Run | The bad version | Expected result |
|---|---|---|
| **1. Stopped in DEV** | One route returns errors (`GET /api/doctors` → 500) in every environment. | DEV deploys it, the DEV smoke test fails, and DEV is rolled back. The build is red, and PROD is never touched. |
| **2. Rolled back in PROD** | The health check fails **only in PROD**: it fails when `DRILL_FAIL_HEALTH=on`, and only the PROD ConfigMap sets that. | DEV passes, you approve, and PROD deploys it. The new pod never becomes Ready, so after 300 s PROD is rolled back. The build is red. |

After both runs, **clean up** with a revert PR and one command in DEV.

The **probe** (`ci/scripts/probe.sh`) runs during each run. Every second it calls `GET /api/health` and
`GET /api/doctors` through the gateway, exactly like a browser does, and it logs every answer with a
timestamp. **Snapshots** (`ci/scripts/release-snapshot.sh`) record which image and digest runs before, during
and after.

### What we expect the probe to show, and why

- **Run 1: some `/api/doctors` failures in DEV.** The bad version starts fine and passes its health check, so
  Kubernetes sends it traffic. Its doctors route returns 500 until the smoke test catches it and the pipeline
  rolls it back. This is the honest cost of a bug that the health check cannot see. The number of failures and
  how long they lasted is the measurement.
- **Run 2: zero failures in PROD.** The bad pod never becomes Ready, so it never receives a request. The old
  pod serves the whole time (`maxUnavailable: 0`).

---

## 2. Before you start

Do this on a **weekday between 09:00 and 19:00 Asia/Dhaka**, not on a holiday. The PROD server is stopped
outside those hours (`infra/terraform/prod/schedule.tf`). Plan for about 1 hour.

- [ ] The last Jenkins build on `main` is **green**, and DEV and PROD run the same commit.
- [ ] The DEV VM has been up for **at least 10 minutes** (a freshly booted VM can jump its clock).
- [ ] DEV is healthy: `vagrant ssh -c "kubectl -n citycare-dev get pods"` shows everything `Running` and Ready.
- [ ] PROD is healthy, and your PC can reach it:
  ```bash
  PROD_URL=$(terraform -chdir=infra/terraform/prod output -raw prod_url)   # http://<ip>.sslip.io
  curl -s -o /dev/null -w '%{http_code}\n' "$PROD_URL/api/health"        # 200
  ```
  If you get no answer, your IP is not in `allowed_ingress_cidrs` (`infra/terraform/prod/terraform.tfvars`).
- [ ] AWS credentials work in WSL (`aws sts get-caller-identity`), and `session-manager-plugin` is installed.
- [ ] You know the admin password (`admin@hcm.local`) for DEV and for PROD. The probe asks for it.
- [ ] Write down the **last good commit** (12 characters): Jenkins → job `citycare` → last green build. Call it `GOOD`.

You need **two terminals**: one for the probe, and one for snapshots and everything else.

---

## 3. Run 1: a bad version stopped in DEV

### 3.1 Start the probe (terminal 1, inside the DEV VM)

```bash
vagrant ssh
cd /vagrant && bash ci/scripts/probe.sh http://127.0.0.1 --label dev-run1
```

The probe asks for the DEV admin password, then prints a line every 30 s. **While it runs, you can type a
short note and press Enter to mark a step**, for example `merged PR A` or `rollback done`. Every mark is
saved with the time. Use this at every step below.

### 3.2 Before-snapshot (terminal 2)

```bash
vagrant ssh -c 'cd /vagrant && bash ci/scripts/release-snapshot.sh dev appointment-service before'
```

The snapshot is written into the newest probe folder, `reports/probe/<run id>/dev-before.txt`.

### 3.3 The bad change (PR A)

On a new branch from `main`, change **only** `services/appointment-service/src/routes/doctors.js`. Make this
the first line inside the `router.get('/', asyncHandler(async (req, res) => {` handler:

```js
    if (process.env.ROLLBACK_DRILL !== 'off') throw new Error('rollback drill #660905: broken route');
```

The `if` is there on purpose: ESLint rejects a bare `throw` that is followed by more code. Check it locally
first: `cd services/appointment-service && npm run lint && npm test`.

Open a PR titled `refs #660905 drill: broken doctors route (must be stopped in DEV)` and merge it.
**Mark: `merged PR A`.**

### 3.4 Watch it (Jenkins, `http://192.168.56.50:8080`, job `citycare`)

Within 2 minutes a build starts. Watch for these stages:

1. **Changes:** the description says `<sha>: appointment-service`. If the log says `Full DEV deploy`, stop
   here: DEV would be recreated and there would be nothing to roll back to.
2. **Deploy DEV:** passes. The bad pod starts and is Ready. **Mark: `bad version live in DEV`.**
   The probe now prints `FAIL /api/doctors HTTP 500` lines.
3. **Smoke test DEV:** `GET /api/doctors` fails. Then you see:
   `==> DEV rollback to the images that ran before`, the old image, and `successfully rolled out`.
   **Mark: `DEV rollback done`.**
4. The build is **red**. Approve PROD, Push to ECR and Deploy PROD are **skipped**.

While the build is still running (between steps 2 and 3), take a during-snapshot if you can:
`vagrant ssh -c 'cd /vagrant && bash ci/scripts/release-snapshot.sh dev appointment-service during'`.

### 3.5 Finish run 1

1. Wait 1 minute, then take the after-snapshot:
   `vagrant ssh -c 'cd /vagrant && bash ci/scripts/release-snapshot.sh dev appointment-service after'`
2. Stop the probe with **Ctrl-C** in terminal 1. It prints `summary.md`.
3. Save the Jenkins console: open the build → **Console Output** → **View as plain text** → save it as
   `jenkins-<build number>.txt` in the same probe folder.
4. `dev-after.txt` must show the **same image and image ID as `dev-before.txt`**.

---

## 4. Run 2: a bad version rolled back in PROD

### 4.1 Start the probe (terminal 1, in WSL, against the public PROD URL)

```bash
cd /mnt/c/Users/BJIT/OneDrive/Desktop/HCM
PROD_URL=$(terraform -chdir=infra/terraform/prod output -raw prod_url)
bash ci/scripts/probe.sh "$PROD_URL" --label prod-run2
```

This goes over the internet, through the same path a user takes. Use marks again.

### 4.2 Before-snapshot (terminal 2, in WSL)

```bash
bash ci/scripts/release-snapshot.sh prod appointment-service before --sha <GOOD>
```

It opens an SSM tunnel, records the PROD image (`<ECR repo>@sha256:<digest>`, which is the **good digest**)
and the ECR digest of `GOOD`, then closes the tunnel.

### 4.3 The bad change (PR B)

On a new branch from `main`, make **two separate commits**. Clean-up (section 5) reverts only the second one.

1. **Commit 1: revert PR A** (`git revert -m 1 <merge commit of A>`), so the doctors route is correct again.
2. **Commit 2: the fault.** It changes two files.
   In `services/appointment-service/src/index.js`, add one check to `healthRoutes`:
   ```js
     app.use(
       healthRoutes('appointment-service', {
         mysql: () => db.pool.query('SELECT 1'),
         rabbitmq: () => { if (!events.isConnected()) throw new Error('not connected'); },
         // rollback drill #660905: DRILL_FAIL_HEALTH is set only in the PROD ConfigMap, so DEV passes and PROD rolls back.
         // (Not NODE_ENV: the Dockerfile sets NODE_ENV=production in every environment.)
         drill: () => { if (process.env.DRILL_FAIL_HEALTH === 'on') throw new Error('rollback drill #660905: bad release'); },
       })
     );
   ```
   In `k3s/prod/22-appointment-service.yaml`, add the switch to the ConfigMap `data:`:
   ```yaml
     DRILL_FAIL_HEALTH: "on"   # rollback drill #660905: PROD-only fault switch, removed by the clean-up PR
   ```
   Do **not** use `NODE_ENV` as the switch. `services/appointment-service/Dockerfile` sets `ENV NODE_ENV=production`,
   so it is `production` in DEV too, and the fault would stop the release in DEV. Do **not** touch `k3s/dev/`
   either: that forces a full DEV deploy. A `k3s/prod/` change is safe. `k3s/prod/deploy.sh` re-applies the PROD
   manifests on every deploy, so the new pod starts with the switch. The old pod keeps the environment it started
   with.
   In PROD, `/health` now answers 503. `/live` still answers 200, so the pod runs without restarts, but it is
   never **Ready** and never receives traffic.
3. `npm run lint && npm test` in `services/appointment-service`, then commit both files together. Note this
   commit's SHA: it is `FAULT_B`, the one commit that clean-up reverts.

Open a PR titled `refs #660905 drill: health check fails in PROD only (must be rolled back in PROD)` and merge
it. **Mark: `merged PR B`.** Note the new commit SHA. Call it `BAD`.

### 4.4 Watch it

1. **Deploy DEV** and **Smoke test DEV** pass. DEV has no `DRILL_FAIL_HEALTH`, so the bad version looks healthy there.
2. **Approve PROD:** click **Release to PROD**. **Mark: `approved`.**
3. **Push to ECR:** the bad image is pushed.
4. **Deploy PROD:** `k3s/prod/deploy.sh` prints `new appointment-service <BAD> sha256:<digest>`. That is the
   **bad digest**. **Mark: `bad version set in PROD`.**
5. **Within the next 5 minutes**, while the rollout waits, take the during-snapshot in terminal 2:
   ```bash
   bash ci/scripts/release-snapshot.sh prod appointment-service during --sha <GOOD> --sha <BAD>
   ```
   It should show a new pod with `ready false` and 0 restarts, while the old pod is still `true`.
6. After 300 s, the log shows `timed out` / `not ready`, then `==> PROD rollback`, the old image and
   `rolled back`. The build ends **red**: `the PROD deploy failed; the earlier images were put back`.
   **Mark: `PROD rollback done`.**

### 4.5 Finish run 2

1. Wait 1 minute, then take the after-snapshot:
   `bash ci/scripts/release-snapshot.sh prod appointment-service after --sha <GOOD> --sha <BAD>`
2. Stop the probe with **Ctrl-C**.
3. Save the Jenkins console as `jenkins-<build number>.txt` in the probe folder. From the build page, also
   download the archived `reports/prod-previous.txt` (the good image, by digest).
4. `prod-after.txt` must show the **same image@digest as `prod-before.txt`**. No alert email is expected:
   `/api/health` stays 200, and nothing lasts the 10 minutes an alert needs.

---

## 5. Clean up

1. **PR C:** revert **only the fault commit** (`git revert FAULT_B`), titled `refs #660905 drill: remove the drill fault`.
   Do **not** revert the whole PR B merge: PR B also holds the revert of PR A, so that would bring the broken
   doctors route back. Its build releases nothing.
   The pipeline compares against the last **green** build, and the drill builds were red, so the net change is
   zero. That is expected.
   If you needed a fix-forward commit for the fault (see section 7), revert that one too, newest first:
   `git revert --no-edit <fix-forward commit> <FAULT_B>`.
   PROD keeps the unused `DRILL_FAIL_HEALTH` key in its ConfigMap until the next PROD deploy. That deploy
   re-applies the manifest without it, and `kubectl apply` removes it. The code no longer reads it, so it does
   nothing in the meantime.
2. **DEV still runs the run-2 image** (it passed in DEV). Put DEV back:
   ```bash
   vagrant ssh -c "kubectl -n citycare-dev rollout undo deployment/appointment-service"
   vagrant ssh -c "kubectl -n citycare-dev get deploy appointment-service -o jsonpath='{.spec.template.spec.containers[0].image}'"
   ```
   The second command must show the `GOOD` tag.
3. ECR keeps the image tagged `BAD`. Tags are immutable, and the ECR lifecycle policy removes old images
   later. Nothing runs it.

---

## 6. What goes on #660905

Everything is in `reports/probe/<run id>/`, one folder per run (git-ignored, so attach the files):

| File | Holds |
|---|---|
| `summary.md` | Requests, failures, error rate, p95/max per endpoint, every failure window, your marks |
| `probe.log` | One line per request: UTC time, epoch ms, endpoint, HTTP status, seconds |
| `events.log` | Start, stop, marks, re-logins |
| `<env>-before/during/after.txt` | Image, digest, pods, ReplicaSets with times, rollout history, events |
| `jenkins-<n>.txt` | The timestamped pipeline log (check its time zone and convert to UTC) |

### Note template (copy into Redmine, one block per run)

```text
Run <1|2>: <bad version stopped in DEV | bad version rolled back in PROD>, build #<n>, <date>

Bad change: <PR link>, commit <BAD sha>
Images
  good: <PROD: repo@sha256:... from prod-before.txt / prod-previous.txt; DEV: image + image ID from dev-before.txt>
  bad:  <PROD: sha256:... from the Deploy PROD log / --sha BAD; DEV: image + image ID from dev-during.txt>
  after the rollback: <same as good? yes/no, from *-after.txt>

Timeline (UTC)
  hh:mm:ss  PR merged
  hh:mm:ss  build started
  hh:mm:ss  bad version deployed (DEV: rollout done / PROD: set image)
  hh:mm:ss  failure detected (DEV: smoke test failed / PROD: rollout timed out after 300 s)
  hh:mm:ss  rollback started
  hh:mm:ss  rollback complete
  hh:mm:ss  build finished (red)
  time to recover (bad version deployed -> rollback complete): <s>

Probe (<URL>, every 1 s: GET /api/health and GET /api/doctors)
  <from> to <to>: <N> requests, <F> failed (<x> %)
  failures: <none | GET /api/doctors HTTP 500 x F, hh:mm:ss-hh:mm:ss>
  why: <run 1: the bad version passed its health check, so it was Ready and served the broken route until
        the smoke test caught it and the pipeline rolled back | run 2: none; the bad pod was never Ready>

Attached: summary.md, probe.log, events.log, snapshots, Jenkins console
```

Also log the time you spent on the ticket.

---

## 7. If something goes wrong

| What you see | Meaning and what to do |
|---|---|
| Run 1: Deploy DEV says `Full DEV deploy` | DEV is incomplete, or a `k3s/dev` file changed in the same commit. Abort the build. Fix DEV first, and keep the drill PR to `services/appointment-service/` only. |
| Run 1 stops at **Lint & unit test** | The test or ESLint caught the change. That is good, but it does not test the rollback. Check that you used the `if (...) throw` form. |
| Run 2: **Deploy DEV** times out (`not ready: appointment-service`, then `DEV rollback`) | The fault also fires in DEV. Check that the check reads `DRILL_FAIL_HEALTH`, not `NODE_ENV` (the Dockerfile sets `NODE_ENV=production` everywhere), and that the key is only in `k3s/prod/`. Keep that build as evidence: it is another bad version stopped in DEV. Then fix forward with a PR that changes the check, and run run 2 again. |
| Run 2 reaches **Released to PROD** | The fault did not fire in PROD. Check that the PROD ConfigMap has `DRILL_FAIL_HEALTH: "on"` (`kubectl -n citycare-prod get cm appointment-service-config -o yaml`) and that the check is inside `healthRoutes`. Then fix forward with PR C. |
| The probe shows `000` on **both** endpoints at the same moment | Your network or the internet path, not the release. Say so in the note. |
| `PROD rollback` says `still not ready after rollback` | Look at `kubectl -n citycare-prod get pods`. Put the good image back by hand with `kubectl -n citycare-prod set image deployment/appointment-service appointment-service=<image from prod-previous.txt>`. |
| `release-snapshot.sh prod`: `instance ... is 'stopped'` | It is outside 09:00–19:00, or a holiday. |
