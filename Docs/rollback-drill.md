# The DEV rollback drill, explained for newcomers

This guide explains what the rollback drill is, why we run it, how to run it, what it does at each step, and
how to read the result. You do not need to know Kubernetes well. Every term is explained the first time it
is used.

The drill is the script [`ci/scripts/rollback-drill.sh`](../ci/scripts/rollback-drill.sh). The short
reference version is in [ci/README.md](../ci/README.md#rollback-drill-dev).

---

## 1. What is it, in one paragraph

A rollback drill is like a fire drill, but for releases. We **ship a broken version of a service on purpose**
while fake users keep using the app. Then we check three things:

1. Did the fake users notice anything? (They should not: **zero failed requests**.)
2. How fast could we go back to the good version? (The **rollback time**.)
3. After going back, is exactly the same good version running as before? (The **image IDs match**.)

The drill does all of this by itself in about 3 minutes and writes a report you can paste into Redmine.

## 2. Why we do it

- It is required by the project plan: **WBS 3.2.5**, Redmine **#660905**.
- Saying "we can roll back" is not enough. The drill **proves** it, with numbers and timestamps.
- If the safety settings of a service were ever changed by mistake (for example, so that the old version is
  stopped before the new one is healthy), the drill would show failed requests and turn **FAIL**.

The drill runs only in **DEV** (the k3s cluster inside the Vagrant VM on your machine). It never touches PROD.

---

## 3. Words you need first

| Word | What it means here |
|---|---|
| **Image** | A packaged, ready-to-run version of a service (code + everything it needs). Our images are called `citycare-hcm-<service>:<tag>`. |
| **Tag** | The label after the `:` in an image name, for example `citycare-hcm-appointment-service:latest`. Many tags can point to the same image. |
| **Image ID / digest** | A long fingerprint (`sha256:...`) of the exact image content. Two images with the same digest are byte-for-byte the same. The drill records two of them: the **k3s image ID** (what the cluster actually runs) and the **Docker image ID** (what Docker on the VM has). |
| **Pod** | One running copy of a service. In DEV each service has 1 pod. |
| **Deployment** | The Kubernetes object that says "run 1 pod of appointment-service with this image". When you change the image, the Deployment replaces the pod. |
| **Revision** | Every time the Deployment's image changes, Kubernetes saves the old setup as a numbered revision (1, 2, 3, ...). We keep the last 5. This history is what makes a rollback possible. |
| **Rolling update** | The way a Deployment swaps old pods for new ones: start a new one, wait until it is healthy, then stop an old one. |
| **`maxSurge: 1`** | During an update, Kubernetes may run **1 extra** pod (so briefly 2 pods: old + new). |
| **`maxUnavailable: 0`** | During an update, **0** pods may be missing. The old pod is never stopped before a new one is healthy. This is the key setting of the whole drill. |
| **Readiness probe** | A health check. Kubernetes calls `GET /health` on the pod every 10 seconds. Only a pod that answers "OK" is **Ready**, and only Ready pods receive traffic. |
| **Crash loop (`CrashLoopBackOff`)** | A pod whose program exits right after it starts. Kubernetes keeps restarting it, waiting a little longer each time. It never becomes Ready. |
| **`kubectl`** | The command-line tool that talks to the Kubernetes (k3s) cluster. |
| **`kubectl rollout undo`** | "Go back to the previous revision." This is the rollback. |
| **`kubectl rollout status`** | "Wait until the update is finished, or give up after a timeout." The drill uses it to **detect** that the update failed. |
| **Traefik** | The front door of the cluster. Every request from a browser comes in through it (on `http://127.0.0.1` inside the VM). |
| **api-gateway** | Our service behind Traefik. It checks the login token and forwards `/api/...` requests to the right service. |
| **Synthetic traffic** | Fake but real-looking requests that the script sends, as if a user were clicking around. Here: read-only, nothing is created or changed. |
| **Error rate** | Failed requests divided by all requests, in %. A request "fails" if the answer is anything other than a 2xx HTTP status (or no answer at all within 5 seconds). |
| **p95** | 95 % of the requests were at least this fast. A common way to describe "normal slowest" speed without letting one odd request dominate. |

---

## 4. The big picture

### Where the fake requests go

```
  rollback-drill.sh (inside the DEV VM)
        |  GET /api/appointments, GET /api/doctors   (about 3-5 per second, logged in as admin)
        v
   Traefik (http://127.0.0.1)
        |
        v
   api-gateway  -- checks the token, forwards -->  appointment-service
                                                   |
                                                   +-- OLD pod  (good image)    Ready      <- gets ALL traffic
                                                   |
                                                   +-- NEW pod  (broken image)  never Ready <- gets NO traffic
```

The broken pod crashes as soon as it starts, so it never becomes Ready, so it never gets any requests.
And because of `maxUnavailable: 0`, Kubernetes is not allowed to remove the old pod until a new pod is Ready.
That never happens, so the old pod keeps serving every request the whole time.

### The timeline of one run

```
 time  0s        30s                    ~120s           ~125s                       ~155s
       |---------|----------------------|---------------|---------------------------|
       traffic   broken release         failure         rollback done              traffic stops,
       starts    (kubectl set image)    detected        (old version Ready again)  report written
                 |<---- up to 90 s ---->|<- rollback -->|
                 |<-------- time to recover ----------->|
```

The numbers are typical, not exact. Your run will have its own times in the report.

---

## 5. Before you start (checklist)

- [ ] **The DEV VM is running.** From the repo root on Windows or WSL: `vagrant up` (and `vagrant status`
      shows it `running`).
- [ ] **DEV is deployed and healthy.** Every service is Running. Inside the VM:
      `kubectl -n citycare-dev get pods`. If DEV is empty, run the Jenkins DEV pipeline first.
- [ ] **You know the admin password** for `admin@hcm.local` in DEV. The script will ask for it. It is never
      printed and never put on a command line.
- [ ] **Nobody is deploying to DEV right now.** A Jenkins build in the middle of the drill would mix up the
      result.

The script itself also checks that the VM user may run `sudo k3s ctr ...` without a password and that the
image of the running service is present in Docker. In the normal Vagrant VM both are already true.

---

## 6. How to run it

Always from the **repo root**, on Windows or in WSL.

**Step 1: dry run first.** It logs in, checks everything and records the current images, but **changes
nothing**:

```bash
make drill-rollback DRILL_ARGS=--check
```

If it ends with `Check passed; nothing was changed.`, you are good to go.

**Step 2: the real drill:**

```bash
make drill-rollback
```

`make drill-rollback` is only a shortcut. It does exactly this:

```bash
vagrant ssh -c 'cd /vagrant && bash ci/scripts/rollback-drill.sh'
```

(`/vagrant` inside the VM is this repo folder, shared from your machine.)

### Options

| Option | Default | What it does |
|---|---|---|
| `--service <name>` | `appointment-service` | Break another service instead. Must be one of the 7 services. Example: `make drill-rollback DRILL_ARGS="--service patient-service"`. Note: the fake requests always call the two appointment-service endpoints. |
| `--check` | off | Dry run (see above). |
| `--help` | | Prints the short help from the top of the script. |

Settings you can pass as environment variables (when running the script directly inside the VM):

| Variable | Default | Meaning |
|---|---|---|
| `SMOKE_USER` | `admin@hcm.local` | Who the fake requests log in as. |
| `SMOKE_PASSWORD` | asked for | The password. If not set, you are asked for it (hidden typing). |
| `BASE_URL` | `http://127.0.0.1` | Where Traefik answers. |
| `ROLLOUT_TIMEOUT` | `90` | Seconds the broken release is given before it counts as failed. |
| `SETTLE_SECONDS` | `30` | Seconds of normal traffic before the release and again after the rollback. |

Example inside the VM (`vagrant ssh`, then `cd /vagrant`):

```bash
ROLLOUT_TIMEOUT=60 bash ci/scripts/rollback-drill.sh
```

---

## 7. What happens, step by step

The script prints a line starting with `==>` for each step, so you can follow along on screen.

### Step 1. Preflight: "Is DEV healthy enough for a drill?"

**What it does**
- Checks that the namespace `citycare-dev` exists and the Deployment `appointment-service` is in it.
- Reads which image the service runs now. This is the **good image** we must get back to.
- Refuses to start if that image is a leftover drill image (name contains `:drill-bad-`). That would mean an
  earlier drill did not finish.
- Checks the service is Ready (`1/1`).
- Checks Docker has the good image (the broken image is built on top of it).
- Checks `sudo k3s ctr images import` works without a password (needed to give the broken image to k3s).
- Asks for the password, logs in at `/api/auth/login`, keeps the token, and forgets the password right away.
- Calls `GET /api/appointments` and `GET /api/doctors` once each. Both must answer `200`.

**Why:** if DEV is already broken, the drill cannot prove anything. Better to stop now than to blame the
rollback for an old problem.

**You see:** `appointment-service runs citycare-hcm-appointment-service:... (1/1 Ready)`, `logged in as ...`,
`GET /api/appointments 200`, `GET /api/doctors 200`.

### Step 2. BEFORE: take a photo of the current state

**What it does:** writes `before.txt` with: the Deployment image, the revision number, how many pods are
Ready, the pod name, whether it is Ready, its restart count, the k3s image ID and the Docker image ID.

**Why:** at the end we compare the AFTER photo with this one. They must show the same image.

With `--check`, the script stops here.

### Step 3. Start the fake users

**What it does:** starts a background loop that, over and over, calls `GET /api/appointments` then
`GET /api/doctors` and then waits 0.3 seconds. That is about 3 to 5 requests per second. Each request is
written as one line to `traffic.log`:

```
<time in ms>  <endpoint>  <HTTP status>  <seconds it took>
```

No response bodies are saved. Then it waits 30 seconds (`SETTLE_SECONDS`) so we have a "normal" baseline.

**Why:** we need proof from the user's side, not just from Kubernetes, that nobody saw an error.

### Step 4. Ship the broken release

**What it does**
1. Builds a new image **on top of the good one**, with only one change: when it starts, it prints
   `rollback drill: this release is broken on purpose` and exits with an error. It is named
   `citycare-hcm-appointment-service:drill-bad-<run id>`.
2. Copies that image into k3s (k3s has its own image store, separate from Docker).
3. Runs `kubectl set image` to tell the Deployment to use the broken image. This is exactly what a real bad
   release looks like to Kubernetes.

**Why build it on the good image?** So the only difference is "it crashes". Everything else (size,
configuration, settings) is the same as a real release.

**What Kubernetes does now:** it starts a second pod with the broken image (allowed by `maxSurge: 1`). That pod
crashes, gets restarted, crashes again: a crash loop. The old pod keeps running (because of
`maxUnavailable: 0`).

### Step 5. Detect the failure

**What it does**
- Runs `kubectl rollout status --timeout=90s` in the background. This waits for the update to finish. It
  never will, so after 90 seconds it gives up with an error. **That error is the detection.**
- While waiting, as soon as the broken pod has crashed at least once, the script records it in `failed.txt`
  (same fields as `before.txt`) and saves the list of pods, replica sets and the last log lines of the broken
  pod in `events.txt`. It does this early because the rollback will delete the broken pod, and then the
  evidence would be gone.

**Why wait 90 seconds?** In real life you also give a release some time before you call it failed. 90 s is
our "detection time". You can change it with `ROLLOUT_TIMEOUT`.

**Safety check:** if the broken release somehow became Ready, the drill stops with an error, because it
would prove nothing. The old image is put back automatically.

**You see:** `Waiting for deployment "appointment-service" rollout to finish: ...` followed by a timeout
error such as `error: timed out waiting for the condition`, then `failure detected at HH:MM:SS.mmm UTC`.
The timeout error is expected: it is the detection, not a problem with the drill.

### Step 6. Roll back

**What it does:** runs `kubectl rollout undo deployment/appointment-service`. Kubernetes takes the setup of
the previous revision (the good image) and makes it current again. Then the script waits (up to 300 s) until
the rollout is complete.

The **rollback time** is measured from the `undo` command until the rollout is complete. Usually only a few
seconds, because the old pod never went away: Kubernetes only has to delete the broken pod.

A detail that surprises people: after the undo, the revision number goes **up**, not back. If the good
version was revision 4 and the broken one 5, the restored good version becomes revision 6. Same image, new
number.

Afterwards the rollout history and the Kubernetes events of the broken pod are added to `events.txt`.

**You see:** `rolled back at HH:MM:SS.mmm UTC, N.N s after the undo`.

### Step 7. AFTER: check everything is back to normal

**What it does**
- Keeps the fake users running for 30 more seconds, then stops them.
- Takes the AFTER photo, `after.txt` (same fields as before).
- Deletes the broken image from Docker and from k3s, then checks it is really gone.

### Then: the report

The script reads `traffic.log` and the three photos and writes `summary.md`. It also prints it on screen.
If any check is FAIL, the script ends with `ERROR: the drill has a FAIL (see the summary)` and a non-zero
exit code.

---

## 8. Why users see no errors (the key idea)

Two settings in [`k3s/dev/22-appointment-service.yaml`](../k3s/dev/22-appointment-service.yaml) do all the work:

```yaml
strategy:
  type: RollingUpdate
  rollingUpdate: { maxSurge: 1, maxUnavailable: 0 }
readinessProbe:
  httpGet: { path: /health, port: http }
```

Think of it as a shift change at a shop counter:

- `maxUnavailable: 0` means **the old worker may not leave the counter until the new worker is ready**.
- The readiness probe is **the manager checking that the new worker is ready** before sending customers to them.
- The broken release is **a new worker who faints the moment they arrive**. They are never ready, so the
  manager never sends customers to them, and the old worker never leaves.
- The rollback is **sending the fainted worker home**. The old worker was there all along.

So customers (the fake users) are served the whole time. If someone ever changed `maxUnavailable` to `1`,
the old pod would be stopped first, there would be no Ready pod for a while, and the drill would show failed
requests.

---

## 9. Reading the results

Every run gets its own folder, named after the start time in UTC:

```
reports/rollback-drill/<run id>/        for example reports/rollback-drill/20261220-093015/
```

The `reports/` folder is git-ignored, so nothing here is committed by accident.

### The files

| File | What is in it |
|---|---|
| `summary.md` | **The one to read and paste into Redmine.** PASS/FAIL checks, times, error rate, images. |
| `before.txt` | Photo before the drill: image, revision, pod, Ready, restarts, k3s image ID, Docker image ID. |
| `failed.txt` | Same photo of the broken release while it was failing. `pod_ready=false`, `pod_waiting=CrashLoopBackOff` (or similar), restarts ≥ 1. |
| `after.txt` | Same photo after the rollback. Should match `before.txt`. |
| `events.txt` | Pods and replica sets during the failure, the broken pod's last log lines, the rollout history after the rollback, and the broken pod's Kubernetes events. |
| `rollout.txt` | The output of `kubectl rollout status` (the timeout and then the successful rollback). |
| `traffic.log` | One line per fake request: time (ms), endpoint, HTTP status, seconds. |

A `--check` run creates a folder ending in `-check` with only `before.txt`.

### The four checks in summary.md

| Check | PASS means |
|---|---|
| **No failed synthetic request** | Every fake request got a 2xx answer during the whole run. If not, the detail column shows which statuses came back (for example `502 x 3`). |
| **After the rollback the same image runs as before** | `after.txt` has the same Deployment image **and** the same k3s image ID as `before.txt`. Same name is not enough; the fingerprint must match too. |
| **The broken release never served; the old pod kept serving** | At detection, the broken pod was not Ready, and the Deployment still had at least 1 Ready pod (the old one). |
| **Broken image deleted from Docker and k3s** | The clean-up worked; no drill image is left behind. |

All four must be PASS for the drill to pass.

### Two different times

- **Rollback time**: from `kubectl rollout undo` until the rollout is complete. This is "how fast can we go
  back once we decide to". Usually a few seconds.
- **Time to recover**: from the bad release until the rollback is complete. This includes the 90 s we gave the
  release before calling it failed, so it is always a bit more than `ROLLOUT_TIMEOUT`.

### The tables

- **Timeline**: the clock time (UTC) of each step and how many seconds after the bad release it happened.
- **Synthetic requests**: two rows. *Whole run* covers everything. *Bad release* covers only the window from
  the bad release until the rollback was complete, the dangerous part. For each: number of requests,
  failed ones, error rate, p95 and slowest response.
- **Images**: Before / Failed release / After, with image name, revision, pod, k3s image ID and Docker image
  ID. Before and After must match. Failed release shows the `drill-bad-` image.

### What a good result looks like (made-up example)

The numbers below are **only an illustration** of the shape of the report, not a real run.

```
| No failed synthetic request                            | PASS | 0 of 520 failed (none) |
| After the rollback the same image runs as before       | PASS | ...same k3s digest     |
| The broken release never served; the old pod kept serving | PASS | broken pod Ready=false, CrashLoopBackOff, 2 restarts; Deployment 1/1 Ready |
| Broken image deleted from Docker and k3s               | PASS |                        |

Rollback time: 3.4 s
Time to recover: 95.1 s
```

---

## 10. The safety net

The drill is built so it cannot leave DEV broken:

- **Only one thing changes:** the chosen Deployment, for about 2 to 3 minutes. No database, no secret, no other
  service, no data.
- **Read-only traffic:** the fake users only read lists. They create nothing.
- **Automatic put-back:** if you press Ctrl-C, or the script fails half way after the broken release, a
  clean-up routine (a shell `trap`) puts the good image back with `kubectl set image` and waits until it is
  Ready. If even that fails, it prints the exact command to run by hand.
- **No leftovers:** the broken image is deleted from Docker and k3s at the end, also after an error.
- **No surprise full deploy:** the drill deliberately does **not** use `deploy-dev.sh`. That script may decide
  DEV needs a full deploy, which deletes the whole `citycare-dev` namespace (and all DEV data).
- **No leftover from a previous run:** if a `drill-bad-` image is still running from an earlier, interrupted
  drill, the script refuses to start and tells you how to fix it.

---

## 11. When something goes wrong

All error messages start with `ERROR:`. Here is what each one means and what to do.

| Message (starts with) | What it means | What to do |
|---|---|---|
| `namespace citycare-dev does not exist` | DEV is not deployed, or `kubectl` talks to the wrong cluster. | Run the Jenkins DEV pipeline. Make sure you run inside the VM (use `make drill-rollback`). |
| `deployment appointment-service is missing` | DEV is incomplete. | Run the Jenkins DEV pipeline. |
| `... runs a drill image ...: an earlier drill did not finish` | A broken image from a previous run is still set. | Inside the VM: `kubectl -n citycare-dev rollout undo deployment/appointment-service`, then run the drill again. |
| `... is not Ready (0/1)` | The service is already unhealthy. | Fix that first: `kubectl -n citycare-dev get pods`, `kubectl -n citycare-dev logs deploy/appointment-service`. |
| `... is not in Docker, so the broken image cannot be built from it` | Docker in the VM does not have the running image (for example after `docker image prune`). | Rebuild/redeploy the service through the DEV pipeline. |
| `needs passwordless sudo for 'k3s ctr images import -'` | The user running the script may not import images into k3s. | Run as the `vagrant` user in the normal VM (that is what `make drill-rollback` does). |
| `set SMOKE_PASSWORD (no terminal to ask for it)` | The script cannot ask you for the password (no interactive terminal). | Run it from a normal terminal, or set `SMOKE_PASSWORD` in the environment. |
| `login as ... failed` | Wrong password, or the auth service is down. | Check the password; check `kubectl -n citycare-dev get pods`. |
| `GET /api/... answered 401/502/000, want 200` | DEV is not answering normally. `000` means no answer at all. | Check the api-gateway and appointment-service pods and Traefik. |
| `the broken release became Ready: the drill cannot prove anything` | The "broken" image did not crash (should not happen). | The good image is put back automatically. Report it; look at `rollout.txt` and `events.txt`. |
| `the rollback did not become Ready within 300s` | The good version did not come back in 5 minutes. | The trap tries to put the good image back. Check `kubectl -n citycare-dev get pods` and the pod logs. |
| `PUT BACK FAILED. Run: kubectl -n citycare-dev rollout undo deployment/...` | Even the automatic put-back failed. | Run the printed command inside the VM, then check the pods. |
| `the drill has a FAIL (see the summary)` | The drill ran to the end, but at least one check failed. | Open `summary.md`, see which check failed, and look at the matching raw file (`traffic.log` for errors, `before.txt`/`after.txt` for images). |

---

## 12. Quick reference

```bash
# from the repo root, Windows or WSL
make drill-rollback DRILL_ARGS=--check          # dry run, changes nothing
make drill-rollback                             # the real drill (~3 minutes)
make drill-rollback DRILL_ARGS="--service patient-service"   # break another service

# the same, by hand
vagrant ssh -c 'cd /vagrant && bash ci/scripts/rollback-drill.sh'

# inside the VM, if something is left broken
kubectl -n citycare-dev rollout undo deployment/appointment-service
```

Result: `reports/rollback-drill/<run id>/summary.md` (paste into Redmine #660905), with `before.txt`,
`failed.txt`, `after.txt`, `events.txt`, `rollout.txt` and `traffic.log` next to it.
