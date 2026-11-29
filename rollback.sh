#!/bin/bash
cd "$(dirname "$0")"

NS=ecommerce
SERVICES="product user order payment search web"
FAILED=0

echo "Applying Kubernetes files..."
kubectl apply -f k8s/

for s in $SERVICES; do
  echo "Waiting for $s..."
  if ! kubectl rollout status deployment/$s -n $NS --timeout=120s; then
    echo "!! $s failed, rolling back to the previous version..."
    kubectl rollout undo deployment/$s -n $NS
    kubectl rollout status deployment/$s -n $NS --timeout=120s
    FAILED=1
  fi
done

if [ $FAILED -eq 0 ]; then
  echo "Deploy finished successfully."
else
  echo "Deploy finished with rollbacks."
fi
exit $FAILED
