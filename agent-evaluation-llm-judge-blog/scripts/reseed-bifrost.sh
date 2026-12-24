#!/usr/bin/env bash
set -euo pipefail
#####################################################################
# reseed-bifrost.sh
# Re-applies Bifrost's Bedrock provider and OTel plugin config and turns
# virtual-key enforcement off again. Bifrost v1.6.x resets
# enforce_auth_on_inference to true when its pod restarts, and agent calls
# then fail with HTTP 401 "virtual_key_required" (agents return HTTP 500).
#####################################################################
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
kubectl delete job/bifrost-seed-provider -n observability --ignore-not-found >/dev/null
kubectl apply -f "$ROOT_DIR/gitops/addons/bifrost/seed-provider-job.yaml" >/dev/null
kubectl wait --for=condition=complete job/bifrost-seed-provider -n observability --timeout=300s >/dev/null
kubectl logs -n observability job/bifrost-seed-provider | tail -2
