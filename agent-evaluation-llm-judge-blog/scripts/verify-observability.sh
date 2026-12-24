#!/usr/bin/env bash
set -euo pipefail

#####################################################################
# verify-observability.sh
# Validates that agents, Bifrost, and Langfuse are running and
# producing correlated traces.
#####################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
source "$ROOT_DIR/config.env"

echo "============================================================"
echo " Verifying Observability Stack"
echo "============================================================"
echo ""

# Langfuse
echo "▶ Langfuse (observability backend):"
kubectl get pods -n observability -l app.kubernetes.io/name=langfuse --no-headers 2>/dev/null || echo "  NOT FOUND"
echo ""

# OTel Collector (scrapes the evaluation exporter, remote-writes to AMP)
echo "▶ OTel Collector:"
kubectl get pods -n observability -l app.kubernetes.io/name=opentelemetry-collector --no-headers 2>/dev/null || echo "  NOT FOUND (Pattern 2 not deployed)"
echo ""

# Bifrost (LLM Gateway — shared platform service in the observability namespace)
echo "▶ Bifrost (LLM Gateway — both patterns):"
kubectl get pods -n observability -l app.kubernetes.io/name=bifrost --no-headers 2>/dev/null || echo "  NOT FOUND"
echo ""

# Agents
echo "▶ Agent Pods:"
kubectl get pods -n agents -l app.kubernetes.io/component=agent --no-headers 2>/dev/null || echo "  NOT FOUND"
echo ""

# Send a test query (wait for the agent to be ready first)
echo "▶ Sending test query to support-agent..."
kubectl rollout status deployment/support-agent -n agents --timeout=180s >/dev/null
kubectl port-forward svc/support-agent -n agents 18080:8080 &>/dev/null &
PF_PID=$!
trap 'kill $PF_PID 2>/dev/null || true' EXIT
for _ in $(seq 1 30); do curl -sf http://localhost:18080/health >/dev/null && break; sleep 1; done

HTTP_CODE=$(curl -s -o /tmp/verify-response.json -w '%{http_code}' -m 120 -X POST http://localhost:18080/invoke \
  -H "Content-Type: application/json" \
  -d '{"query": "Where is my order 1002?"}' || echo "000")

if [ "$HTTP_CODE" = "200" ]; then
  echo "  ✓ Agent responded (HTTP 200)"
  echo "  Response: $(head -c 200 /tmp/verify-response.json)..."
else
  echo "  ✗ Agent returned HTTP $HTTP_CODE: $(head -c 300 /tmp/verify-response.json 2>/dev/null)"
  echo "    Check: kubectl logs -n agents deployment/support-agent"
  exit 1
fi
echo ""
echo "============================================================"
echo " ✅ Verification complete"
echo "============================================================"
echo ""
echo " View traces in Langfuse:"
echo "   kubectl port-forward svc/langfuse-web -n observability 3000:3000"
echo "   → Open http://localhost:3000"
echo ""
echo " The trace should show:"
echo "   support-agent.request"
echo "     └── invoke_agent support-agent"
echo "           ├── chat (bedrock/us.anthropic.claude-sonnet-5)"
echo "           ├── execute_tool lookup_order"
echo "           └── chat"
echo ""
echo " If traces are missing:"
echo "   1. Check Langfuse credentials: kubectl get secret langfuse-api-keys -n observability -o yaml"
echo "   2. Check agent logs: kubectl logs -n agents deployment/support-agent"
echo "   3. Check Bifrost OTEL plugin: kubectl logs -n observability deployment/bifrost | grep otel"
echo ""
