# ARD-007 · Frontend

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 2 Dec 2026

## 1. Status
**Accepted**, 2 Dec 2026.

## 2. Context
The brief requires "a screen the customer uses". CityCare has four kinds of users, each with their own pages:

| Role | What they do |
|---|---|
| Patient | Find a doctor, book a slot, see bills and pay, read notifications |
| Doctor | Run the daily schedule, complete visits, write notes |
| Receptionist | Book for walk-in patients, take payments |
| Admin | Manage staff and see clinic-wide numbers |

**Why a separate component:** the web portal changes for different reasons and at a different pace from the backend. A layout fix shouldn't need a backend release, and the reverse. It also has a different runtime need: once built, it is just files.

## 3. Decision

| Layer | Choice |
|---|---|
| UI library | **React 18** |
| Page routing | React Router 6 |
| Build tool | **Vite 5**, which outputs static HTML, JavaScript and CSS |
| Serving | **nginx (Alpine)**, which serves the files and forwards `/api/*` to the api-gateway |
| API access | Relative `/api` URLs only (`frontend/src/api.js`), so the same build works in every environment |
| Image | A two-stage Docker build: Node builds the files, then nginx serves them. The final image is about 74 MB. |
| Port | 80 in the container. In local dev, the Vite dev server runs on 3000 and forwards `/api` to `localhost:8000`. |

## 4. Options considered

| Option | Why not chosen |
|---|---|
| **Next.js (server-side rendering)** | Needs a Node.js server running all the time, about 100–200 MB more memory. Its main benefit is search-engine visibility for public pages, but every page here sits behind a login, so it adds cost and moving parts for no gain. |
| **Angular** | A larger framework with more boilerplate for a small portal. React has the bigger ecosystem and is quicker to work with. |
| **Server-rendered pages from the backend** (Express templates) | Ties the UI to one backend service and breaks the "one business job per service" rule. |
| **Create React App / webpack** | CRA is deprecated. Vite builds much faster and needs almost no configuration. |
| **Node.js `serve` instead of nginx** | nginx serves static files with far less memory and also does the `/api` forwarding, so no separate proxy is needed. |
| **Hosting on S3 + CloudFront** | Cheap, but DEV (local VM) and PROD would then work differently, and the brief wants every service in containers on Kubernetes (must-have 3). |

## 5. Why this stack
- **The production runtime is static files only.** No application code runs on the server. nginx serves files, which makes it small (74 MB), fast and hard to attack.
- **One build for every environment.** The app calls relative `/api` URLs, and whatever serves it (Vite in dev, nginx in Docker or Kubernetes) forwards them to the gateway. The same image moves from DEV to PROD unchanged, which must-have 4 requires.
- **Same-origin calls.** The browser talks only to the site it loaded from, so there are no cross-origin problems and no gateway address built into the code.
- **React + Vite** gives fast builds in CI, a huge ecosystem and simple code to explain.

## 6. Consequences
**Positive**
- A tiny, quick-starting container with no server-side code.
- Frontend and backend release independently.
- The same image runs in DEV and PROD.

**Negative, and how it's handled**
- **nginx won't start if it can't resolve `api-gateway`.** It looks up the address once at startup. In Compose and Kubernetes the gateway always exists, so this is fine. If start order becomes a problem, use a `resolver` and a variable in `proxy_pass` so the lookup happens per request.
- **The JWT is stored in the browser.** A cross-site-scripting bug could steal it. React escapes output by default, and tokens expire after 8 hours. Moving to an `httpOnly` cookie is the upgrade.
- **Everything renders in the browser.** The first load is slightly slower than server-rendered pages. That's acceptable for a logged-in portal.

## 7. Links
- ARD-001 API gateway (the target of `/api`).
- Handbook §3.1 (a screen the customer uses), must-haves 3 (Kubernetes) and 4 (same build in DEV and PROD).
