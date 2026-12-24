"""Evaluation metrics exporter: Langfuse judge scores -> Prometheus metrics.

Every POLL_SECONDS the exporter reads the LLM-as-a-judge scores Langfuse wrote
in the last WINDOW_MINUTES, works out which agent and evaluator each score
belongs to (scores are named after their evaluation rule, "<agent>:<evaluator>"),
applies the strictness
threshold for that agent and evaluator, and exposes the results on /metrics:

  agent_eval_pass_ratio{agent,evaluator}            share of scores >= threshold
  agent_eval_score_avg{agent,evaluator}             mean 0-1 score in the window
  agent_eval_scores_in_window{agent,evaluator}      number of scores in the window
  agent_eval_threshold{agent,evaluator}             pass bar from evaluation.yaml
  agent_eval_scores_total{agent,evaluator,result}   counter of scores seen (pass/fail)
  agent_eval_last_score_timestamp_seconds{agent,evaluator}
  agent_eval_exporter_last_success_timestamp_seconds, agent_eval_exporter_errors_total

The OTel Collector scrapes /metrics and remote-writes to Amazon Managed
Service for Prometheus. Thresholds come from the eval-thresholds ConfigMap
written by scripts/setup-evaluation.sh, so strictness can change without any
new judge calls.
"""

import base64
import json
import logging
import os
import threading
import time
from collections import defaultdict
from datetime import datetime, timedelta, timezone

import httpx
from fastapi import FastAPI, Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Gauge, generate_latest

logging.basicConfig(level=logging.INFO)
log = logging.getLogger("eval-exporter")

LANGFUSE_HOST = os.getenv("LANGFUSE_HOST", "http://langfuse-web.observability:3000")
WINDOW_MINUTES = int(os.getenv("WINDOW_MINUTES", "60"))
POLL_SECONDS = int(os.getenv("POLL_SECONDS", "60"))
THRESHOLDS_FILE = os.getenv("THRESHOLDS_FILE", "/etc/eval/thresholds.json")
DEFAULT_THRESHOLD = float(os.getenv("DEFAULT_THRESHOLD", "0.7"))

_auth = base64.b64encode(
    f"{os.environ['LANGFUSE_PUBLIC_KEY']}:{os.environ['LANGFUSE_SECRET_KEY']}".encode()
).decode()
_client = httpx.Client(base_url=LANGFUSE_HOST, headers={"Authorization": f"Basic {_auth}"}, timeout=30)

L = ["agent", "evaluator"]
PASS_RATIO = Gauge("agent_eval_pass_ratio", "Share of judge scores at or above the strictness threshold", L)
SCORE_AVG = Gauge("agent_eval_score_avg", "Mean judge score (0-1) in the rolling window", L)
IN_WINDOW = Gauge("agent_eval_scores_in_window", "Number of judge scores in the rolling window", L)
THRESHOLD = Gauge("agent_eval_threshold", "Strictness threshold applied to the score", L)
LAST_SCORE = Gauge("agent_eval_last_score_timestamp_seconds", "Time of the newest judge score", L)
SCORES_TOTAL = Counter("agent_eval_scores_total", "Judge scores seen by the exporter", L + ["result"])
LAST_SUCCESS = Gauge("agent_eval_exporter_last_success_timestamp_seconds", "Time of the last successful poll")
ERRORS = Counter("agent_eval_exporter_errors_total", "Failed polls of the Langfuse API")

_agent_by_observation: dict[str, str] = {}
_seen_scores: dict[str, float] = {}


def _thresholds() -> dict:
    try:
        with open(THRESHOLDS_FILE) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def _agent_for(observation_id: str | None) -> str:
    if not observation_id:
        return "unknown"
    if observation_id not in _agent_by_observation:
        resp = _client.get(f"/api/public/observations/{observation_id}")
        name = resp.json().get("name", "") if resp.status_code == 200 else ""
        _agent_by_observation[observation_id] = name.removesuffix(".request") or "unknown"
    return _agent_by_observation[observation_id]


def _labels(score: dict) -> tuple[str, str]:
    """Score name is the rule name: "<agent>:<evaluator>[--<judge>]"."""
    name = score["name"]
    if ":" in name:
        agent, evaluator = name.split(":", 1)
    else:  # scores from rules not created by setup-evaluation.sh
        agent, evaluator = _agent_for(score.get("observationId")), name
    return agent, evaluator.split("--")[0]


def _fetch_scores(since: datetime) -> list[dict]:
    scores, page = [], 1
    while True:
        resp = _client.get("/api/public/v2/scores", params={
            "source": "EVAL", "fromTimestamp": since.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "limit": 100, "page": page,
        })
        resp.raise_for_status()
        body = resp.json()
        scores += body.get("data", [])
        if page >= body.get("meta", {}).get("totalPages", 1):
            return scores
        page += 1


def poll_once() -> None:
    now = datetime.now(timezone.utc)
    scores = _fetch_scores(now - timedelta(minutes=WINDOW_MINUTES))
    thresholds = _thresholds()
    values, newest = defaultdict(list), {}

    for s in scores:
        if s.get("value") is None:
            continue
        agent, evaluator = _labels(s)
        key = (agent, evaluator)
        bar = thresholds.get(agent, {}).get(evaluator, DEFAULT_THRESHOLD)
        values[key].append(float(s["value"]))
        ts = datetime.fromisoformat(s["timestamp"].replace("Z", "+00:00")).timestamp()
        newest[key] = max(newest.get(key, 0), ts)
        if s["id"] not in _seen_scores:
            _seen_scores[s["id"]] = ts
            SCORES_TOTAL.labels(agent, evaluator, "pass" if s["value"] >= bar else "fail").inc()

    for g in (PASS_RATIO, SCORE_AVG, IN_WINDOW, THRESHOLD, LAST_SCORE):
        g.clear()
    for (agent, evaluator), vals in values.items():
        bar = thresholds.get(agent, {}).get(evaluator, DEFAULT_THRESHOLD)
        PASS_RATIO.labels(agent, evaluator).set(sum(v >= bar for v in vals) / len(vals))
        SCORE_AVG.labels(agent, evaluator).set(sum(vals) / len(vals))
        IN_WINDOW.labels(agent, evaluator).set(len(vals))
        THRESHOLD.labels(agent, evaluator).set(bar)
        LAST_SCORE.labels(agent, evaluator).set(newest[(agent, evaluator)])

    cutoff = (now - timedelta(minutes=WINDOW_MINUTES * 2)).timestamp()
    for sid in [k for k, ts in _seen_scores.items() if ts < cutoff]:
        del _seen_scores[sid]
    LAST_SUCCESS.set(time.time())
    log.info("poll ok: %d scores, %d agent/evaluator pairs", len(scores), len(values))


def _loop() -> None:
    while True:
        try:
            poll_once()
        except Exception as exc:  # keep serving last values; alert on errors_total
            ERRORS.inc()
            log.warning("poll failed: %s", exc)
        time.sleep(POLL_SECONDS)


app = FastAPI(title="Agent evaluation metrics exporter")


@app.on_event("startup")
def _start() -> None:
    threading.Thread(target=_loop, daemon=True).start()


@app.get("/health")
def health():
    return {"status": "healthy"}


@app.get("/metrics")
def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)
