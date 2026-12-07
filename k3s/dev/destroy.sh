#!/usr/bin/env bash
# Remove CityCare DEV from k3s: every workload, Secret and data volume in the citycare-dev namespace.
# The next ./deploy.sh starts from empty databases with freshly generated secrets.
#
#   ./destroy.sh        asks for confirmation
#   ./destroy.sh -y     no question (for scripts)
#
# The images imported into k3s are kept, so the next deploy is fast.
set -euo pipefail
NS=citycare-dev

kubectl get namespace "$NS" >/dev/null 2>&1 || { echo "Namespace $NS does not exist, nothing to do."; exit 0; }

if [[ "${1:-}" != "-y" ]]; then
  read -r -p "Delete namespace $NS with ALL its data (databases included)? Type 'yes': " answer
  [[ "$answer" == "yes" ]] || { echo "Cancelled."; exit 1; }
fi

kubectl delete namespace "$NS" --wait=true --timeout=300s
echo "Done: $NS deleted."
