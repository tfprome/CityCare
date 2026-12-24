# ARD-013 · Release pipeline: Jenkins, build once, deploy through SSM

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 24 Dec 2026

## 1. Status
**Accepted.** Recorded on 24 Dec 2026; the decision has been in use since the platform was built. PROD deploys through Run Command since 21 Dec 2026 (Redmine #660862).

## 2. Context
Must-have 4: a change to one service reaches PROD without manual steps except an approval, as the same build that passed DEV, and can be rolled back. PROD has no open admin port.

## 3. Decision
- **Jenkins** in the DEV VM, set up from code, with one `ci/Jenkinsfile`.
- Each changed service is **built once**. The same image goes to DEV, then to ECR, and PROD runs it by digest.
- The only manual step is the approval before PROD.
- Jenkins has its own AWS user, which can only assume the role `role-ci`. With it, Jenkins starts the deploy **on the server through SSM Run Command**.

## 4. Options considered
| Option | Why not |
|---|---|
| GitHub Actions, GitLab CI | Hosted runners cannot reach the DEV VM on the PC. |
| Jenkins on AWS | Costs money and memory; only one server is allowed. |
| Jenkins with `kubectl` through an SSM tunnel (used first) | Needed a personal AWS key: the permissions boundary does not let a role open SSM sessions. |
| A release triggered by a Git tag | Not required. A tag records the final release only. |
| Building again for PROD | PROD would not run what was tested. |

## 5. Why this choice
Jenkins runs next to DEV at no cost. With Run Command, no port is opened, no personal key is used, and the secrets are read on the server and never pass through Jenkins.

## 6. Consequences
**Positive**
- Bad releases were stopped in DEV and rolled back in PROD without a failed request caused by the release (21 Dec 2026).
- Jenkins finds the server by its name tag, so a rebuild needs no change in Jenkins.

**Negative, and how it's handled**
- **Jenkins is off when the PC is off.** Releases happen in working hours only; `k3s/prod/deploy.sh` works without Jenkins.
- **One release at a time:** a build that waits for approval blocks the next one, for up to 8 hours.

## 7. Links
`ci/README.md` · [ARD-009](ARD-009-testing-in-the-pipeline.md) · [Technical Specification §4.6](../technical-specification.md)
