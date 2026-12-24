# ARD-017 · No trusted TLS certificate in PROD

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 24 Dec 2026

## 1. Status
**Accepted.** Decided 22 Dec 2026 (Redmine #661121).

## 2. Context
WBS 4.2.3 planned HTTPS with cert-manager and Let's Encrypt. PROD may not have a fixed IP address, a load balancer or a bought domain.

## 3. Decision
PROD is used over **HTTP**, and the security group lets in **only the office addresses**. Port 443 answers with Traefik's self-signed certificate. cert-manager is not installed.

## 4. Options considered
| Option | Why not |
|---|---|
| Let's Encrypt for `<ip>.sslip.io` | The IP changes every morning, so a new certificate is needed each day. The check also needs port 80 open to everyone. |
| A load balancer or CloudFront with an AWS certificate | A load balancer is forbidden, and there is no domain. |
| Our own certificate authority | Every user would have to install it. |

## 5. Why this choice
With a new address every day, a trusted certificate would add a daily point of failure for a site that only the office can reach.

## 6. Consequences
**Positive**
- No extra component on the 4 GB node.

**Negative, and how it's handled**
- **Logins and tokens cross the network unencrypted.** Limited to the office addresses. **Do not open PROD to the internet or use real patient data without TLS.**
- **Before real use:** a domain and a fixed address, then cert-manager in front of the same ingress.

## 7. Links
[Edge security](../edge-security.md) · `infra/terraform/prod/network.tf`
