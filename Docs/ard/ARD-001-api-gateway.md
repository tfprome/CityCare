# ARD-001 · API gateway

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 2 Dec 2026

## 1. Status
**Accepted**, 2 Dec 2026.

## 2. Context
CityCare has five backend services. If the browser called each one directly:

- **Every service would be public.** Each would need its own public address, CORS settings and protection against abuse.
- **Internal APIs could leak.** Services call each other on `/internal/*` paths, protected by a shared key. These must never be reachable from the internet.
- **The frontend would need to know every service's address**, so moving or splitting a service would break the app.

The client also wants "nothing public that does not have to be" (must-have 7).

**So we need one small front door** that knows where each request goes and applies the same protection to all of them.

## 3. Decision
A dedicated **api-gateway** service is the only backend component reachable from outside. Every request under `/api/*` passes through it.

| Layer | Choice |
|---|---|
| Language and runtime | Node.js 22 |
| Web framework | Express 4 |
| Routing | `http-proxy-middleware`, which maps `/api/<area>` to the owning service and strips the `/api` prefix |
| Abuse protection | `express-rate-limit`: 300 requests per minute per client on `/api`, and 20 login attempts per 15 minutes on `/api/auth/login` |
| Cross-origin access | `cors`, with allowed origins set by `CORS_ORIGIN` |
| Health | `/live` and `/health` for the gateway itself. `/api/health` combines the health of every service. |
| Port | 8000 |

Routing table (`services/api-gateway/src/index.js`):

| Public path | Goes to |
|---|---|
| `/api/auth`, `/api/users` | auth-service |
| `/api/patients` | patient-service |
| `/api/doctors`, `/api/appointments` | appointment-service |
| `/api/invoices` | billing-service |
| `/api/notifications` | notification-service |
| `/internal/*` | **nowhere.** It is not routed, so it can't be reached from outside. |

## 4. Options considered

| Option | Why not chosen |
|---|---|
| **Browser calls each service directly** | Exposes every service, multiplies CORS and rate-limit settings, and leaks internal APIs. Fails must-have 7. |
| **nginx as the gateway** | Good at proxying, but rate limits per route, the combined health check and future logic such as request IDs would all be written in nginx configuration, which is harder to test and explain. We already use nginx where it is strongest: serving the frontend's static files (ARD-007). |
| **Kong / Traefik / a full API-gateway product** | Powerful, but it needs its own database or CRDs, plugins and memory. PROD runs on **one `t3a.medium` (4 GB)** shared by every service, both databases and monitoring, so a heavy gateway is not affordable. |
| **AWS API Gateway** | A managed service outside the cluster. DEV runs on a local VM, so DEV and PROD would differ. It also adds cost and needs a load balancer path, which the AWS rules forbid. |
| **Kubernetes Ingress only** | Ingress routes traffic but doesn't rate-limit per route or combine health checks by itself. An ingress will still sit in front of the frontend in Kubernetes. The gateway stays the single place for API rules. |

## 5. Why this stack
- **Same language as four other services.** One toolchain (npm, Node base image, lint, tests) and one way of logging and health checking, which means less to learn and maintain.
- **Small and fast to start.** Under 100 lines of code, low memory, and it starts in under a second. That suits Kubernetes rollouts and the single small server.
- **Explicit and readable.** The routing table, rate limits and health aggregation are plain code that can be shown and defended line by line at the presentation.
- **Stateless.** It stores nothing, so it can be restarted, scaled or rolled back freely.

## 6. Consequences
**Positive**
- One public surface. Every rule (rate limits, CORS, which paths are exposed) lives in one place.
- Internal service APIs are unreachable from outside by design.
- `/api/health` gives one page with every service's health and each one's database and queue status. It's useful for monitoring and the live demo (must-have 5).

**Negative, and how it's handled**
- **The gateway is a single point of failure.** It is stateless, so Kubernetes restarts it in seconds. Its readiness probe stops traffic to a broken copy, and it can run 2 replicas if memory allows.
- **There's one extra network hop** per request, adding about 1 ms. That's negligible for this workload.
- **Rate limits are kept in memory per copy.** With 2 replicas each copy counts separately. That's acceptable at clinic scale, and a shared store (Redis) would be the upgrade if needed.

## 7. Links
- ARD-007 Frontend: nginx forwards `/api` to this gateway.
- Handbook must-haves 4 (release one service alone), 5 (health) and 7 (nothing public that need not be).
