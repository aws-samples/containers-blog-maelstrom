#!/usr/bin/env bash
set -euo pipefail

#####################################################################
# verify-evaluation.sh [minutes]
# Checks that judge scores landed on agent traces in the last N minutes
# (default 60) and prints the average score per agent and evaluator.
# Exits non-zero if no scores were found.
#####################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MINUTES="${1:-60}"
NS=observability
LOCAL_PORT="${LANGFUSE_LOCAL_PORT:-3097}"

PK=$(kubectl get secret langfuse-api-keys -n "$NS" -o jsonpath='{.data.LANGFUSE_PUBLIC_KEY}' | base64 -d)
SK=$(kubectl get secret langfuse-api-keys -n "$NS" -o jsonpath='{.data.LANGFUSE_SECRET_KEY}' | base64 -d)

kubectl port-forward svc/langfuse-web -n "$NS" "$LOCAL_PORT:3000" >/dev/null 2>&1 &
PF_PID=$!
trap 'kill $PF_PID 2>/dev/null || true' EXIT
for _ in $(seq 1 30); do curl -sf "http://localhost:$LOCAL_PORT/api/public/health" >/dev/null && break; sleep 1; done

echo "▶ Evaluation rules:"
LF_PK="$PK" LF_SK="$SK" LF_HOST="http://localhost:$LOCAL_PORT" MINUTES="$MINUTES" python3 - <<'EOF'
import base64, json, os, sys, urllib.request
from collections import defaultdict
from datetime import datetime, timedelta, timezone
host, auth = os.environ["LF_HOST"], base64.b64encode(f"{os.environ['LF_PK']}:{os.environ['LF_SK']}".encode()).decode()
def get(path):
    req = urllib.request.Request(host + path, headers={"Authorization": f"Basic {auth}"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)
for rule in get("/api/public/unstable/evaluation-rules?limit=50")["data"]:
    paused = f"  ⚠ {rule.get('pausedReason')} (re-run setup-evaluation.sh to resume)" if rule.get("status") == "paused" else ""
    print(f"  {rule['name']:<45} sampling={rule.get('sampling')} status={rule.get('status')}{paused}")

since = (datetime.now(timezone.utc) - timedelta(minutes=int(os.environ["MINUTES"]))).strftime("%Y-%m-%dT%H:%M:%SZ")
scores, page = [], 1
while True:
    d = get(f"/api/public/v2/scores?source=EVAL&fromTimestamp={since}&limit=100&page={page}")
    scores += d["data"]
    if page >= d["meta"].get("totalPages", 1): break
    page += 1

agent_of = {}
def agent_for(obs_id):
    if obs_id not in agent_of:
        name = get(f"/api/public/observations/{obs_id}").get("name", "") if obs_id else ""
        agent_of[obs_id] = name.removesuffix(".request") or "unknown"
    return agent_of[obs_id]

stats = defaultdict(list)
for s in scores:
    if s.get("value") is not None:
        agent, _, ev = s["name"].partition(":")   # score name = rule name "<agent>:<evaluator>"
        if not ev:
            agent, ev = agent_for(s.get("observationId")), s["name"]
        stats[(agent, ev.split("--")[0])].append(s["value"])

print(f"\n▶ Judge scores in the last {os.environ['MINUTES']} min:")
if not stats:
    print("  ✗ No scores yet. Send traffic, wait ~1 min, and check Langfuse → Evaluators for errors.")
    sys.exit(1)
print(f"  {'agent':<22}{'evaluator':<20}{'scored':>7}{'avg':>7}{'min':>7}")
for (agent, name), vals in sorted(stats.items()):
    print(f"  {agent:<22}{name:<20}{len(vals):>7}{sum(vals)/len(vals):>7.2f}{min(vals):>7.2f}")
print(f"\n  ✓ {len(scores)} scores found")
EOF
