# The way in: security group, SSM-only access, CORS (TLS out of scope)

Redmine **#661121** · WBS 4.2.3 · acceptance: "SG review" (HTTPS: out of scope, see §4).
The check is the script `k3s/prod/check-edge.sh` (read-only, AWS CLI and curl from the PC).

## 1. Security group review (`infra/terraform/prod/network.tf`)

| Rule | Value | Why |
|---|---|---|
| Inbound TCP 80, 443 | from `allowed_ingress_cidrs` only (`terraform.tfvars`: the office IPs while building; `0.0.0.0/0` only for the checkpoint and the demo) | Traefik, the only way to the site |
| Inbound SSH 22 | **none** | admin access is SSM Session Manager only |
| Inbound 6443 (Kubernetes API) | **none** | `kubectl` goes through an SSM port-forward (`k3s/prod/lib/access.sh`); Jenkins deploys through SSM Run Command on the node |
| Anything else inbound | none | |
| Outbound | all | SSM, ECR, S3, the k3s install, Databricks |

The instance:
- **No SSH key pair.** Nobody can log in with SSH, even if port 22 were opened.
- **IMDSv2 required** (`http_tokens = "required"`). A server-side request forgery cannot read the role credentials with a plain GET.
- **An instance profile.** The node role does ECR pulls, the S3 kubeconfig upload and SSM.
- **The SSM agent is online.**

## 2. CORS (`services/api-gateway/src/lib/cors.js`)

- **The browser never makes a cross-origin call.** It calls `/api` on the site's own origin: nginx forwards `/api/` to the gateway in Docker and k3s, and the Vite proxy does the same in dev. So no other website needs CORS.
- **Before #661121 the code read as "allow everything".** It said `origin: (CORS_ORIGIN || '*').split(',')` with `credentials: true`. In fact `['*']` matches no origin in the `cors` package, so nothing was open, but only by accident.
- **Now:**
  - `CORS_ORIGIN` unset or empty means no cross-origin access: no `Access-Control-Allow-*` header for any other site, on requests or on preflights.
  - A comma-separated list of exact origins opens the API to those sites only.
  - `"*"` is refused at start, because with credentials it would let any site call the API as the logged-in user.
- **PROD sets `CORS_ORIGIN: ""` explicitly** (`k3s/prod/30-api-gateway.yaml`).
- **Tests:** `services/api-gateway/test/cors.test.js` (5 tests, all 20 gateway tests pass).

## 3. Check (22 Dec 2026, PROD, before this change was deployed)

`k3s/prod/check-edge.sh`: **15 of 15 PASS** (`reports/edge-20261222-162855.md`).

| Area | Check | Expected | Actual | Result |
|---|---|---|---|---|
| sg | security groups on the instance | 1 | 1 | PASS |
| sg | inbound ports | tcp/443, tcp/80 | tcp/443, tcp/80 | PASS |
| sg | SSH (22) allowed in | no | no | PASS |
| sg | Kubernetes API (6443) allowed in | no | no | PASS |
| instance | SSH key pair | none | none | PASS |
| instance | IMDSv2 required | required | required | PASS |
| instance | instance profile (role) attached | yes | yes | PASS |
| instance | SSM agent | Online | Online | PASS |
| ports | 22 (SSH) from the PC | closed | closed | PASS |
| ports | 6443 (Kubernetes API) from the PC | closed | closed | PASS |
| ports | 80 (HTTP, Traefik) from the PC | open | open | PASS |
| cors | GET from `https://evil.example`: Allow-Origin | none | none | PASS |
| cors | preflight from `https://evil.example`: Allow-Origin | none | none | PASS |
| cors | GET from another sslip.io site: Allow-Origin | none | none | PASS |
| cors | same-origin GET: status | 200 | 200 | PASS |

Inbound sources: the two office /32 addresses (`allowed_ingress_cidrs`). **After the gateway change was deployed** (23 Dec 2026): again **15 of 15 PASS** (`reports/edge-20261223-101650.md`). The CORS rows are now closed by design, not by accident.

## 4. TLS: out of scope

cert-manager and Let's Encrypt are not done, by decision (22 Dec 2026). The reasons:
- **The public IP changes at every daily start** (no Elastic IP, no domain allowed), so a certificate for `<ip>.sslip.io` would be needed again every day.
- **Let's Encrypt's HTTP-01 check must reach port 80 from anywhere,** while `allowed_ingress_cidrs` limits it to the office.

Port 443 is open and serves Traefik's self-signed default certificate. Plain HTTP stays the way in. Over HTTP the login and the JWT cross the network unencrypted, so the site is reachable only from the office addresses.
