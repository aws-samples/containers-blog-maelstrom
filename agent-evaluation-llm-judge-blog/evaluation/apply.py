#!/usr/bin/env python3
"""Apply evaluation/evaluation.yaml to Langfuse.

Creates or updates, through the Langfuse public API:
  1. One LLM connection ("bifrost") that points Langfuse's judge calls at the
     Bifrost gateway, which routes them to Amazon Bedrock.
  2. Model prices for the judge models, so judge cost shows up in Langfuse.
  3. One LLM-as-a-judge evaluator per evaluator prompt (and per judge).
  4. One evaluation rule per agent and evaluator, with the agent's sampling.
It also writes the strictness thresholds as JSON for the metrics exporter.

Idempotent: evaluators get a new version only when their prompt or judge
changes, existing rules are patched, and rules removed from the file are deleted.

Environment: LANGFUSE_HOST, LANGFUSE_PUBLIC_KEY, LANGFUSE_SECRET_KEY,
BIFROST_BASE_URL (as seen from inside the cluster). Requires PyYAML.
Usage: apply.py <evaluation.yaml> <thresholds-output.json>
"""

import base64
import json
import os
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path

import yaml

HOST = os.environ["LANGFUSE_HOST"].rstrip("/")
AUTH = base64.b64encode(
    f"{os.environ['LANGFUSE_PUBLIC_KEY']}:{os.environ['LANGFUSE_SECRET_KEY']}".encode()
).decode()
BIFROST_BASE_URL = os.environ.get("BIFROST_BASE_URL", "http://bifrost.observability:8080/v1")
PROVIDER = "bifrost"
RULE_NAME = re.compile(r"^[a-z0-9-]+:[a-z0-9-]+(--[a-z0-9-]+)?$")  # <agent>:<evaluator>

# Where each evaluator prompt variable comes from on the "<agent>.request" span.
# metadata.tool_calls / metadata.available_tools are JSON strings set by the
# agent runtime.
VARIABLE_SOURCES = {
    "input": {"source": "input"},
    "output": {"source": "output"},
    "tool_calls": {"source": "metadata", "jsonPath": "$.tool_calls"},
    "available_tools": {"source": "metadata", "jsonPath": "$.available_tools"},
}

OUTPUT_DEFINITION = {
    "dataType": "NUMERIC",
    "reasoning": {"description": "One or two sentences explaining the score, quoting the evidence."},
    "score": {"description": "A number between 0 and 1, where 1 is best."},
}


def api(method, path, body=None, ok=(200, 201, 204)):
    req = urllib.request.Request(
        f"{HOST}{path}",
        method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Authorization": f"Basic {AUTH}", "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            raw = resp.read()
            return resp.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as err:
        detail = err.read().decode(errors="replace")
        if err.code in ok:
            return err.code, None
        sys.exit(f"ERROR {method} {path} -> HTTP {err.code}: {detail[:1500]}")


def list_all(path):
    items, page = [], 1
    while True:
        sep = "&" if "?" in path else "?"
        _, data = api("GET", f"{path}{sep}page={page}&limit=50")
        items += data.get("data", [])
        meta = data.get("meta", {})
        if page >= meta.get("totalPages", 1):
            return items
        page += 1


def main(config_path, thresholds_path):
    root = Path(config_path).parent
    cfg = yaml.safe_load(Path(config_path).read_text())
    judges = cfg["judges"]
    default_judge = cfg["judge"]
    catalog = cfg["evaluators"]

    # 1. Judge connection: Langfuse -> Bifrost (OpenAI-compatible) -> Bedrock.
    api("PUT", "/api/public/llm-connections", {
        "provider": PROVIDER,
        "adapter": "openai",
        "secretKey": "bifrost-internal",  # Bifrost does not check it; Bedrock auth is Pod Identity
        "baseURL": BIFROST_BASE_URL,
        "customModels": sorted({j["model"] for j in judges.values()}),
        "withDefaultModels": False,
    })
    print(f"✓ LLM connection '{PROVIDER}' -> {BIFROST_BASE_URL}")

    # 2. Judge model prices (only when set), so judge spend is visible.
    existing_models = {m["modelName"] for m in list_all("/api/public/models")}
    for name, judge in judges.items():
        if "inputPrice" not in judge or judge["model"] in existing_models:
            continue
        pattern = "(?i)^" + re.escape(judge["model"]) + "$"
        api("POST", "/api/public/models", {
            "modelName": judge["model"], "matchPattern": pattern, "unit": "TOKENS",
            "inputPrice": judge["inputPrice"], "outputPrice": judge["outputPrice"],
        })
        print(f"✓ Model price for {judge['model']} ({name})")

    # 3. Evaluators: one family per (evaluator, judge). Only re-version on change.
    current = {e["name"]: e for e in list_all("/api/public/unstable/evaluators") if e.get("scope") == "project"}
    evaluator_vars = {}

    def ensure_evaluator(ev_name, judge_name):
        family = ev_name if judge_name == default_judge else f"{ev_name}--{judge_name}"
        if family in evaluator_vars:
            return family
        prompt = (root / "evaluators" / f"{ev_name}.md").read_text().strip()
        model_cfg = {"provider": PROVIDER, "model": judges[judge_name]["model"]}
        cur = current.get(family)
        unchanged = cur and cur.get("prompt", "").strip() == prompt and (cur.get("modelConfig") or {}).get("model") == model_cfg["model"]
        if unchanged:
            evaluator_vars[family] = cur["variables"]
            print(f"  = evaluator {family} (v{cur.get('version')}, unchanged)")
        else:
            _, created = api("POST", "/api/public/unstable/evaluators", {
                "type": "llm_as_judge", "name": family, "prompt": prompt,
                "outputDefinition": OUTPUT_DEFINITION, "modelConfig": model_cfg,
            })
            evaluator_vars[family] = created["variables"]
            print(f"✓ evaluator {family} v{created.get('version')} (judge {judge_name}, vars {created['variables']})")
        return family

    # 4. Evaluation rules, plus the thresholds the exporter applies.
    rules = {r["name"]: r for r in list_all("/api/public/unstable/evaluation-rules")}
    wanted, thresholds = set(), {}
    print("\n  agent                evaluator          judge          sampling  pass bar")
    for agent in cfg["agents"]:
        a_name = agent["name"]
        judge_name = agent.get("judge", default_judge)
        sampling = float(agent["sampling"]) if "sampling" in agent else cfg["coverage"][agent.get("coverage", "medium")]
        for item in agent["evaluators"]:
            ev = item if isinstance(item, dict) else {"name": item}
            level = ev.get("strictness", agent.get("strictness", "medium"))
            bar = catalog[ev["name"]]["strictness"][level]
            family = ensure_evaluator(ev["name"], ev.get("judge", judge_name))
            rule_name = f"{a_name}:{family}"
            wanted.add(rule_name)
            thresholds.setdefault(a_name, {})[ev["name"]] = bar
            body = {
                "name": rule_name,
                "evaluator": {"name": family, "scope": "project", "type": "llm_as_judge"},
                "target": "observation",
                "enabled": True,
                "sampling": sampling,
                # Only the "<agent>.request" span carries a top-level "agent" metadata
                # key (set by agents/shared/agent_runtime.py), so this matches
                # exactly one observation per request for this agent.
                "filter": [{"type": "stringObject", "column": "metadata", "key": "agent", "operator": "=", "value": a_name}],
                "mapping": [{"variable": v, **VARIABLE_SOURCES[v]} for v in evaluator_vars[family]],
            }
            if rule_name in rules:
                # PATCH needs "target" to validate the filter and mapping.
                patch = {k: body[k] for k in ("evaluator", "target", "enabled", "sampling", "filter", "mapping")}
                patch["evaluator"] = {k: v for k, v in body["evaluator"].items() if k != "type"}
                rule_id = rules[rule_name]["id"]
                if rules[rule_name].get("status") == "paused":
                    # Langfuse pauses a rule after judge errors (for example
                    # LLM_CONNECTION_AUTH_INVALID). Toggle it to resume.
                    print(f"  ! {rule_name} was paused ({rules[rule_name].get('pausedReason')}); resuming")
                    api("PATCH", f"/api/public/unstable/evaluation-rules/{rule_id}", {"enabled": False})
                api("PATCH", f"/api/public/unstable/evaluation-rules/{rule_id}", patch)
            else:
                api("POST", "/api/public/unstable/evaluation-rules", body)
            print(f"  {a_name:<20} {ev['name']:<18} {ev.get('judge', judge_name):<14} {sampling:<9} {bar} ({level})")

    for name, rule in rules.items():
        if RULE_NAME.match(name) and name not in wanted:
            api("DELETE", f"/api/public/unstable/evaluation-rules/{rule['id']}")
            print(f"✓ deleted rule {name} (no longer in evaluation.yaml)")

    Path(thresholds_path).write_text(json.dumps(thresholds, indent=2))
    print(f"\n✓ {len(wanted)} evaluation rules active; thresholds written to {thresholds_path}")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2])
