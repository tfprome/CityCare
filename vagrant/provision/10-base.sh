#!/usr/bin/env bash
# Base packages, swap and timezone. Safe to run again.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

echo "==> base packages"
apt-get update -qq
apt-get install -y -qq ca-certificates curl gnupg git jq python3 unzip openssl >/dev/null

echo "==> timezone"
timedatectl set-timezone Asia/Dhaka

# A small swapfile as a safety net for build peaks; k3s runs fine with swap on a single node.
if ! swapon --show=NAME --noheadings | grep -qx /swapfile; then
  echo "==> 2 GB swapfile"
  [[ -f /swapfile ]] || { fallocate -l 2G /swapfile; chmod 600 /swapfile; mkswap /swapfile >/dev/null; }
  swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
echo 'vm.swappiness=10' > /etc/sysctl.d/99-citycare.conf
sysctl -q --system
