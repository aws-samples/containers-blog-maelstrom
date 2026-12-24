---
inclusion: always
---

# Agent Evaluation (LLM-as-a-judge) on Amazon EKS — Project Steering

## Purpose

Companion code for the blog "From Traces to Quality Scores: Continuous Agent
Evaluation on Amazon EKS". It extends the observability patterns sample with
continuous LLM-as-a-judge evaluation of live agent traces.

## Architecture (do not change without updating the blog)

```
Agent (Strands) ── OTLP ──► Langfuse ── evaluation rules ──► judge (Nova Pro)
   │                          ▲   │                         via Bifrost → Bedrock
   └─ LLM calls ─► Bifrost ─► Bedrock   └─ scores ─► eval-exporter (/metrics)
                                                     │
                     OTel Collector (scrape + SigV4 remote write) ─► AMP ─► Grafana
```

- Agents never call Bedrock directly. All model traffic (agents and judge) goes
  through Bifrost, the only component with Bedrock IAM permissions.
- Langfuse is the trace store and runs the evaluators. Judge connection:
  provider `bifrost`, OpenAI adapter, base URL `http://bifrost.observability:8080/v1`.
  Langfuse needs `LANGFUSE_LLM_CONNECTION_WHITELISTED_HOST` (SSRF allowlist) and
  `ENCRYPTION_KEY` for this.
- Pod Identity: Bifrost (Bedrock), OTel Collector (`aps:RemoteWrite`), Grafana
  (AMP query). Agents and the exporter have no AWS permissions.
- All services are ClusterIP; access through `kubectl port-forward`.

## Conventions

- Every agent uses `agents/shared/agent_runtime.py`: one new Strands `Agent`
  per request (never a shared global agent), and one `<agent>.request` span with
  `langfuse.observation.input`, `langfuse.observation.output`, and metadata
  `agent`, `available_tools`, `tool_calls`. Evaluation rules filter on that span name.
- Multi-agent delegation is a plain HTTP tool call; httpx instrumentation
  propagates `traceparent`, so delegated agents join the caller's trace.
- `evaluation/evaluation.yaml` is the single source of truth for judges,
  coverage/sampling, strictness and per-agent evaluators. `evaluation/apply.py`
  must stay idempotent (patch rules, re-version evaluators only on change).
- Strictness is applied by the exporter, never by Langfuse, so it costs no judge calls.
- Use a judge from a different model family than the agents. The judge must
  support forced tool calls (Langfuse structured output).
- `config.env` is the single configuration source for scripts. No secrets in
  Git: setup-infra.sh generates them and keeps existing ones on re-run.
- One Dockerfile for all apps; `APP_MODULE` selects the FastAPI app.

## Metrics contract (dashboard and blog depend on these names)

`agent_eval_pass_ratio`, `agent_eval_score_avg`, `agent_eval_scores_in_window`,
`agent_eval_threshold`, `agent_eval_scores_total{result}`,
`agent_eval_last_score_timestamp_seconds`, labels `agent`, `evaluator`.
