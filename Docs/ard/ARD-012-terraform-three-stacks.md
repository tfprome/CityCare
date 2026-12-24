# ARD-012 · Infrastructure as code: Terraform in three stacks

**Project:** CityCare · **Owner:** Prome · **Version:** v1, 24 Dec 2026

## 1. Status
**Accepted.** Recorded on 24 Dec 2026; the decision has been in use since the platform was built (no Ansible: decided 4 Dec 2026).

## 2. Context
Must-have 2: nothing is built by hand. PROD must be destroyed and rebuilt to prove it, but the databases, images and backups must survive that.

## 3. Decision
**Terraform**, split by how long things live:
- `bootstrap/`: the bucket for the Terraform state;
- `persistent/`: data disk, S3 buckets, ECR, alert topic, Jenkins' AWS user and role;
- `prod/`: network, server, roles, schedules. It can be destroyed at any time.

The server installs k3s itself at first start (`user_data`). The DEV VM is built with Vagrant and shell scripts.

## 4. Options considered
| Option | Why not |
|---|---|
| One Terraform stack | Destroying PROD would also delete the data. |
| Terraform and Ansible | A second tool and an SSH or SSM connection, to run what is one install command. |
| CloudFormation, Pulumi | No advantage here; Terraform is the most widely known. |
| DynamoDB for state locking | Not on the list of allowed services. S3 can lock by itself (`use_lockfile`). |

## 5. Why this choice
A rebuild touches one stack only, so it cannot delete the data by mistake. Terraform shows a plan before each change, and the required tags are set in one place.

## 6. Consequences
**Positive**
- PROD was destroyed and rebuilt in 19 min 4 s with all data kept (23 Dec 2026).
- Everything can be removed cleanly at handover.

**Negative, and how it's handled**
- **A change to `user_data` replaces the server.** That is the rebuild path, which is tested.
- **SSM secrets are not in Terraform,** because their values would be stored in the state. A script creates them ([ARD-014](ARD-014-secrets-parameter-store.md)).

## 7. Links
`infra/terraform/README.md` · [Technical Specification §4.4](../technical-specification.md)
