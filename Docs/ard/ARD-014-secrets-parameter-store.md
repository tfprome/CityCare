# ARD-014 · Secrets: SSM Parameter Store

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 24 Dec 2026

## 1. Status
**Accepted.** Recorded on 24 Dec 2026; the decision has been in use since the platform was built.

## 2. Context
Must-have 7: no secrets in code or images. PROD needs about 20 passwords and keys. They must survive a server rebuild, because the databases on the kept disk still use them.

## 3. Decision
- **PROD:** encrypted parameters in SSM Parameter Store under `/trainee-30256/citycare/`. `infra/scripts/prod-secrets.sh` creates the missing ones, and `deploy.sh` turns them into Kubernetes Secrets.
- **DEV:** `deploy.sh` generates random values in the cluster.
- Each service gets only its own database and broker login.

## 4. Options considered
| Option | Why not |
|---|---|
| AWS Secrets Manager | $0.40 per secret per month; Parameter Store is free. |
| HashiCorp Vault | Needs its own server. |
| Sealed Secrets, SOPS | Encrypted secrets in Git, plus a key to protect and back up. |
| Terraform resources | The values would be readable in the Terraform state. |

## 5. Why this choice
It is free, controlled by IAM, and named in the AWS guideline. One source is enough to build all Kubernetes Secrets again after a rebuild.

## 6. Consequences
**Positive**
- No secret is in Git, in an image or in a Jenkins log. gitleaks checks every build.
- The rebuild on 23 Dec needed no new password.

**Negative, and how it's handled**
- **A database password must be changed in the database and in SSM.** Steps: [Runbook §10](../runbook.md#10-change-a-password-or-key). They have not been rehearsed.
- **Kubernetes Secrets are readable by a cluster administrator.** Only people with AWS access to the kubeconfig have that right.

## 7. Links
[Least privilege](../least-privilege.md) · [Technical Specification §4.8](../technical-specification.md)
