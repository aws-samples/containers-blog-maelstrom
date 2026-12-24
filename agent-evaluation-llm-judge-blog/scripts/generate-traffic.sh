#!/usr/bin/env bash
set -euo pipefail

#####################################################################
# generate-traffic.sh <agent> [rounds]
# Sends the prompts for <agent> from evaluation/prompts/test-prompts.json.
#   ./scripts/generate-traffic.sh support-agent
#   ./scripts/generate-traffic.sh orchestrator-agent 3   # 3 rounds, for sampling demos
#####################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
AGENT="${1:?usage: generate-traffic.sh <agent> [rounds]}"
ROUNDS="${2:-1}"
PROMPTS="$ROOT_DIR/evaluation/prompts/test-prompts.json"
LOCAL_PORT="${AGENT_LOCAL_PORT:-18090}"

python3 -c "import json,sys; sys.exit(0 if sys.argv[2] in json.load(open(sys.argv[1])) else 1)" "$PROMPTS" "$AGENT" \
  || { echo "✗ No prompts for '$AGENT' in $PROMPTS"; exit 1; }

kubectl rollout status deployment/"$AGENT" -n agents --timeout=120s >/dev/null
kubectl port-forward svc/"$AGENT" -n agents "$LOCAL_PORT:8080" >/dev/null 2>&1 &
PF_PID=$!
trap 'kill $PF_PID 2>/dev/null || true' EXIT
for _ in $(seq 1 30); do curl -sf "http://localhost:$LOCAL_PORT/health" >/dev/null && break; sleep 1; done

python3 - "$PROMPTS" "$AGENT" "$ROUNDS" "http://localhost:$LOCAL_PORT/invoke" <<'EOF'
import json, sys, time, urllib.request
prompts, agent, rounds, url = json.load(open(sys.argv[1]))[sys.argv[2]], sys.argv[2], int(sys.argv[3]), sys.argv[4]
ok = failed = 0
for r in range(rounds):
    for i, p in enumerate(prompts, 1):
        start = time.time()
        req = urllib.request.Request(url, data=json.dumps({"query": p["query"]}).encode(),
                                     headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=180) as resp:
                body = json.load(resp)
            tools = ",".join(c["name"] for c in body.get("tool_calls", [])) or "-"
            print(f"[{r+1}.{i}] {time.time()-start:5.1f}s tools={tools:<40} {p['query'][:60]}")
            print(f"       → {body['response'][:160].replace(chr(10), ' ')}")
            ok += 1
        except Exception as exc:
            print(f"[{r+1}.{i}] FAILED {exc}: {p['query'][:60]}")
            failed += 1
print(f"\n{agent}: {ok} succeeded, {failed} failed. Scores appear in Langfuse within ~1 minute.")
sys.exit(1 if failed else 0)
EOF
