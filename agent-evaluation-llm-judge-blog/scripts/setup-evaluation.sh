#!/usr/bin/env bash
set -euo pipefail

#####################################################################
# setup-evaluation.sh
# Applies evaluation/evaluation.yaml to Langfuse: the judge connection
# (through Bifrost), the evaluator prompts, and one evaluation rule per
# agent and evaluator. Then publishes the strictness thresholds as the
# eval-thresholds ConfigMap that the metrics exporter reads.
#
# Safe to re-run after editing evaluation.yaml.
# Requires: kubectl, python3 with PyYAML (pip install pyyaml).
#####################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
source "$ROOT_DIR/config.env"

python3 -c 'import yaml' 2>/dev/null || { echo "✗ PyYAML is missing: pip install pyyaml"; exit 1; }

NS=observability
LOCAL_PORT="${LANGFUSE_LOCAL_PORT:-3098}"

echo "============================================================"
echo " Applying evaluation config to Langfuse"
echo "============================================================"

# The judge calls run in the Langfuse worker, which reads the Bifrost allowlist
# (LANGFUSE_LLM_CONNECTION_WHITELISTED_HOST) and ENCRYPTION_KEY only at start.
# If it started before Argo CD applied that config, restart it.
for d in langfuse-web langfuse-worker; do
  if ! kubectl exec -n "$NS" deploy/$d -- sh -c '[ -n "$LANGFUSE_LLM_CONNECTION_WHITELISTED_HOST" ] && [ -n "$ENCRYPTION_KEY" ]' 2>/dev/null; then
    echo "  Restarting $d to load the judge allowlist and encryption key..."
    kubectl rollout restart deployment/$d -n "$NS" >/dev/null
    kubectl rollout status deployment/$d -n "$NS" --timeout=600s >/dev/null
  fi
done

LANGFUSE_PUBLIC_KEY=$(kubectl get secret langfuse-api-keys -n "$NS" -o jsonpath='{.data.LANGFUSE_PUBLIC_KEY}' | base64 -d)
LANGFUSE_SECRET_KEY=$(kubectl get secret langfuse-api-keys -n "$NS" -o jsonpath='{.data.LANGFUSE_SECRET_KEY}' | base64 -d)
export LANGFUSE_PUBLIC_KEY LANGFUSE_SECRET_KEY

# Port-forward binds to localhost only.
kubectl port-forward svc/langfuse-web -n "$NS" "$LOCAL_PORT:3000" >/dev/null 2>&1 &
PF_PID=$!
TMP_DIR=$(mktemp -d)
trap 'kill $PF_PID 2>/dev/null || true; rm -rf "$TMP_DIR"' EXIT
export LANGFUSE_HOST="http://localhost:$LOCAL_PORT"
for _ in $(seq 1 30); do curl -sf "$LANGFUSE_HOST/api/public/health" >/dev/null && break; sleep 1; done

# Bifrost URL as Langfuse sees it from inside the cluster.
export BIFROST_BASE_URL="http://bifrost.observability:8080/v1"

python3 "$ROOT_DIR/evaluation/apply.py" "$ROOT_DIR/evaluation/evaluation.yaml" "$TMP_DIR/thresholds.json"

kubectl create configmap eval-thresholds -n "$NS" \
  --from-file=thresholds.json="$TMP_DIR/thresholds.json" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
echo "✓ ConfigMap eval-thresholds updated (the exporter picks it up within ~1 min)"
echo ""
echo " Next: ./scripts/generate-traffic.sh support-agent"
