#!/usr/bin/env bash
# Scanners used by ci/Jenkinsfile: Trivy (images) and gitleaks (secrets).
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
GITLEAKS_VERSION=8.30.1

if ! command -v trivy >/dev/null; then
  echo "==> Trivy"
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://aquasecurity.github.io/trivy-repo/deb/public.key | gpg --dearmor --yes -o /etc/apt/keyrings/trivy.gpg
  echo "deb [signed-by=/etc/apt/keyrings/trivy.gpg] https://aquasecurity.github.io/trivy-repo/deb generic main" \
    > /etc/apt/sources.list.d/trivy.list
  apt-get update -qq
  apt-get install -y -qq trivy >/dev/null
fi
trivy --version | head -1

if ! gitleaks version 2>/dev/null | grep -q "$GITLEAKS_VERSION"; then
  echo "==> gitleaks $GITLEAKS_VERSION"
  tmp=$(mktemp -d)
  curl -fsSL "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_linux_x64.tar.gz" \
    | tar -xz -C "$tmp" gitleaks
  install -m 0755 "$tmp/gitleaks" /usr/local/bin/gitleaks
  rm -rf "$tmp"
fi
echo "gitleaks $(gitleaks version)"
