#!/usr/bin/env bash
# Remove CityCare from the PROD k3s node: every workload and Kubernetes Secret in citycare-prod.
#
#   ./destroy.sh               asks for confirmation
#   ./destroy.sh -y            no question (for scripts)
#   ./destroy.sh --purge-pvs   also delete the 3 PersistentVolume objects
#
# The DATA IS KEPT either way: the volumes are hostPath with reclaim policy Retain, on the persistent
# EBS volume (infra/terraform/persistent). The next ./deploy.sh binds them again and the databases
# open with the same passwords from SSM. Wiping the data is a handover step (terraform destroy in persistent/).
#
# Needs a tunnel to the k3s API and the kubeconfig that deploy.sh writes (see README).
set -euo pipefail
NS=citycare-prod
export KUBECONFIG=${PROD_KUBECONFIG:-$HOME/.kube/citycare-prod.yaml}
YES=false
PURGE_PVS=false
for arg in "$@"; do
  case "$arg" in
    -y) YES=true ;;
    --purge-pvs) PURGE_PVS=true ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) echo "Unknown option: $arg (see --help)" >&2; exit 2 ;;
  esac
done

kubectl get nodes >/dev/null 2>&1 || { echo "ERROR: kubectl cannot reach PROD ($KUBECONFIG). Open the SSM tunnel first." >&2; exit 1; }

if ! $YES; then
  read -r -p "Delete namespace $NS in PROD (the data on the EBS volume is kept)? Type 'yes': " answer
  [[ "$answer" == "yes" ]] || { echo "Cancelled."; exit 1; }
fi

if kubectl get namespace "$NS" >/dev/null 2>&1; then
  kubectl delete namespace "$NS" --wait=true --timeout=300s
  echo "Done: $NS deleted."
else
  echo "Namespace $NS does not exist."
fi

if $PURGE_PVS; then
  kubectl delete pv -l app.kubernetes.io/part-of=citycare,environment=prod --ignore-not-found
  echo "PersistentVolume objects deleted (the files under /var/lib/citycare-data are kept)."
fi
