# ARD-011 · Kubernetes: k3s with plain manifests

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 24 Dec 2026

## 1. Status
**Accepted.** Recorded on 24 Dec 2026; the decision has been in use since the platform was built (no Helm: decided 3 Dec 2026).

## 2. Context
Must-have 3 asks for containers on Kubernetes. PROD may use one `t3a.medium` (2 vCPU, 4 GB), and DEV runs on the engineer's PC.

## 3. Decision
**k3s** in DEV and PROD, one node each. Everything is described in **plain YAML files** under `k3s/`, applied by one `deploy.sh` per environment. The databases and RabbitMQ run in the cluster as StatefulSets.

## 4. Options considered
| Option | Why not |
|---|---|
| Amazon EKS | About $73 a month for the control plane alone, and not on the list of allowed services. |
| kind, minikube | Made for a laptop, not for a server. |
| kubeadm | The same result with more parts to install and update. |
| Helm, Kustomize | Another layer to learn and debug, for seven services and three data stores. |
| Argo CD | Needs several hundred MB of memory on a 4 GB node. |
| Amazon RDS, DocumentDB | Extra monthly cost, and not on the list of allowed services. |

## 5. Why this choice
k3s is complete Kubernetes in one program. It brings an ingress (Traefik), storage and metrics, and starts by itself with the server. With plain files, what is in Git is what runs.

## 6. Consequences
**Positive**
- The same distribution, and nearly the same files, in DEV and PROD.
- A new engineer needs to know only `kubectl` and YAML.

**Negative, and how it's handled**
- **One node: no high availability.** A server failure means downtime. Handled by drills, alerts, backups and a 19-minute rebuild ([Recovery Plan](../recovery.md)).
- **DEV and PROD files repeat content.** The differences are listed in `k3s/prod/README.md`.
- **The k3s version is not pinned** (`k3s_version` is empty): a rebuild installs the newest stable version. On 24 Dec that was v1.37.4. Pin it before relying on long-term rebuilds.

## 7. Links
`k3s/dev/`, `k3s/prod/` · [Technical Specification §4.2, §4.3](../technical-specification.md)
