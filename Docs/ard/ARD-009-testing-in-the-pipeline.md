# ARD-009 · Testing in the release pipeline (lint, unit tests, API smoke test)

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 15 Dec 2026

## 1. Status
**Accepted**, 15 Dec 2026. Redmine #660858, #660859, #660860.

It replaces the working decision of 7 Dec 2026 ("smoke tests only, no unit tests"). That decision went against BR-04.2 ("every release shall pass unit tests") and the pipeline design in the project plan (§5, stage 3), so it is reversed here.

## 2. Context
Must-have 4 says that a change to one service reaches PROD **tested**, security-checked, and as the same build that passed DEV. Before this record, the only test was a 4-check smoke test after the DEV deploy, and it reached 2 of the 5 services. A broken handler in billing or notifications could pass the pipeline and reach the approval step.

Constraints:
- The Jenkins VM has Docker, Trivy and gitleaks, but not Node or Python. Two languages (Node 22, Python 3.12) would mean two runtimes on the VM, kept in step with the images by hand.
- The runtime images are deliberately small (no npm, no pip, non-root). Tests and dev tools must not end up in them.
- Only the changed service may be rebuilt and released (must-have 4, "on its own").
- The smoke test also runs against PROD, so it must not change data.

## 3. Decision
Three layers, each one a step in `ci/Jenkinsfile` and a script in `ci/scripts/` that also runs by hand:

| Layer | What | Where | When |
|---|---|---|---|
| Lint | ESLint 10 (`js.configs.recommended`) for the Node services; ruff (`E, F, I, B, UP`) for notification-service | Dockerfile `test` stage, `ci/scripts/test.sh` | each changed service, before the build |
| Unit tests | `node:test` (built into Node, so no test framework to install); pytest + FastAPI `TestClient` | same | same |
| API smoke test | 11 read-only checks through nginx and the gateway: one call per service, plus 401 for a missing or forged token and 404 for `/api/internal/*` | `ci/scripts/smoke-test.sh` | after every DEV and PROD rollout; a failure rolls back |

**Tests run inside Docker.** Each service's Dockerfile has a `test` stage built from the same base image as the runtime. `test.sh` runs `docker build --target test-report --output type=local,…` and gets back the exit codes, the lint output and a JUnit XML file. The runtime stage doesn't depend on the test stage, so BuildKit skips it in a normal build: the image that goes to DEV and PROD is byte-for-byte what it was before.

**What the unit tests cover:** the logic that needs no database. That is JWT checks, role checks and the internal key; error handling (500s hide their message); `/health` (a hanging check counts as down after 2 s); the gateway's routing table, path rewrite, aggregated health, and that internal endpoints can't be reached; slot generation; invoice totals and rounding; notification de-duplication, and that a failed email keeps the in-app notification. Database queries are left to the smoke test, which runs against the real MongoDB and MySQL in DEV.

## 4. Options considered
| Option | Why not |
|---|---|
| **Smoke test only** (the 7 Dec decision) | It finds a broken service only after it is deployed to DEV, and gives no unit-level evidence for must-have 4 or BR-04.2. |
| **Install Node and Python on the Jenkins VM** | Two more runtimes to provision and keep at the same versions as the images. A test could pass on the VM's Node and fail on the image's Node; this happened while building this: a test passed on Node 24 and failed on the image's Node 22. |
| **Run tests in the runtime image** | The runtime image has no npm or pip and no dev dependencies on purpose. Adding them would make every PROD image bigger and give Trivy more to report. |
| **Jest / Mocha, flake8 + black** | Jest brings about 300 packages for what `node:test` does built in. Ruff replaces flake8, isort and pyupgrade in one tool. |
| **Integration tests against real databases in CI** | They need MongoDB, MySQL and RabbitMQ containers next to Jenkins for each build. The DEV smoke test already runs against the real databases after each deploy. |
| **Write tests in the smoke test (register, book, pay)** | That changes data, and the same script runs against PROD. |

## 5. Why this choice
- **Same runtime as production:** the tests run on `node:22-alpine3.25` and `python:3.12-alpine`, the bases of the shipped images.
- **Nothing new on the Jenkins VM:** Docker is already there.
- **The release stays per-service:** `test.sh` reads `reports/changed.txt`, like `build.sh`.
- **Evidence for each release:** `reports/test/<svc>/junit.xml` and `lint.txt`, results on the Jenkins build page (junit plugin), and `reports/smoke-dev.txt` / `smoke-prod.txt` with a response time per check.

## 6. Consequences
**Positive**
- A lint error or failing test stops the release before the image is built, so it never reaches DEV.
- All 5 services and both databases are checked after every rollout, and the security behaviour (401, 404 on internal endpoints) is tested on every release.
- Developers can run the same checks locally: `ci/scripts/test.sh <svc>`, or `npm test` / `pytest` inside a service.

**Negative, and how it's handled**
- **The shared `lib/` files are copied in 4 services, and so are their tests.** Each service is its own build context. The copies are identical, and a change to one should be copied to the others.
- **There is about 1 minute of extra pipeline time per changed service** (dev dependencies are installed in the test stage). BuildKit caches the dependency layer, so unchanged lockfiles reuse it.
- **The frontend has no unit tests.** It is a static React build. The smoke test checks that nginx serves it and proxies `/api`.
- **The admin-only smoke checks need an admin smoke user.** With another role they are skipped with a warning, not failed (`citycare-dev-smoke-user`).

## 7. Links
- `ci/scripts/test.sh`, `ci/scripts/smoke-test.sh`, `ci/Jenkinsfile`, `ci/README.md`
- `services/*/Dockerfile` (`test` and `test-report` stages), `services/*/test/`, `services/notification-service/tests/`
- BRD BR-04.2 · project plan §5 · must-have 4 (handbook §4)
