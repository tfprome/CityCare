#!/usr/bin/env bash
# Single-node k3s on the private-network IP, with its built-in Traefik on port 80.
set -euo pipefail
: "${VM_IP:?VM_IP is not set}"

# The interface that holds the private IP (enp0s8 on VirtualBox), so flannel does not pick the NAT one.
IFACE=$(ip -o -4 addr show | awk -v ip="$VM_IP" '$4 ~ "^"ip"/" {print $2; exit}')
[[ -n $IFACE ]] || { echo "ERROR: no interface has $VM_IP" >&2; exit 1; }

mkdir -p /etc/rancher/k3s
cat > /etc/rancher/k3s/config.yaml <<YAML
node-ip: ${VM_IP}
flannel-iface: ${IFACE}
write-kubeconfig-mode: "0600"
YAML

if ! systemctl is-active -q k3s; then
  echo "==> k3s (${K3S_CHANNEL:-stable} channel) on $IFACE / $VM_IP"
  curl -sfL https://get.k3s.io | INSTALL_K3S_CHANNEL="${K3S_CHANNEL:-stable}" sh -
fi

echo "==> waiting for the node"
for _ in $(seq 1 60); do
  k3s kubectl get nodes 2>/dev/null | grep -q ' Ready ' && break
  sleep 5
done
k3s kubectl get nodes -o wide

# kubectl for the vagrant user.
install -d -o vagrant -g vagrant -m 700 /home/vagrant/.kube
install -o vagrant -g vagrant -m 600 /etc/rancher/k3s/k3s.yaml /home/vagrant/.kube/config
