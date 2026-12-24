"""Shared FastAPI runtime for the evaluation agents.

Every agent in this sample is a Strands agent behind a small FastAPI app. This
module gives all of them the same request handling so their traces have the
same shape, which is what the Langfuse evaluation rules depend on:

  <agent>.request                 <- one span per HTTP request (scored by the judge)
    input    = the user's query            (langfuse.observation.input)
    output   = the agent's final answer    (langfuse.observation.output)
    metadata = agent, available_tools, tool_calls
    └── invoke_agent <agent>      <- Strands SDK span (model calls, tool calls)

Evaluation rules in Langfuse target observations named "<agent>.request", so
each agent is scored on exactly one observation per request, even when several
agents take part in one trace (the multi-agent scenario).

A new Strands Agent is created for every request. Reusing one Agent object
would carry conversation history from earlier requests into later ones, which
changes the answers and makes evaluation scores meaningless.

Import this module only after init_telemetry() has run, so the Strands SDK
picks up the configured tracer provider.
"""

import json
import logging
import os
from typing import Any, Callable, Sequence

from fastapi import FastAPI, HTTPException, Request
from opentelemetry import context as otel_context
from opentelemetry import propagate, trace
from pydantic import BaseModel
from strands import Agent
from strands.models.openai import OpenAIModel

logger = logging.getLogger(__name__)

BIFROST_ENDPOINT = os.getenv("BIFROST_ENDPOINT", "http://bifrost.observability:8080")
MODEL_ALIAS = os.getenv("BIFROST_MODEL_ALIAS", "bedrock/us.anthropic.claude-sonnet-5")

_tracer = trace.get_tracer("agent-eval.runtime")


class InvokeRequest(BaseModel):
    query: str


class InvokeResponse(BaseModel):
    response: str
    tool_calls: list[dict[str, Any]] = []
    tokens_input: int = 0
    tokens_output: int = 0


def _tool_name(tool: Callable) -> str:
    return getattr(tool, "tool_name", None) or getattr(tool, "__name__", str(tool))


def _extract_tool_calls(messages: Sequence[dict]) -> list[dict[str, Any]]:
    """Return the tool calls the agent made, in order, with their status.

    Strands stores the conversation as Bedrock-style content blocks: the model
    emits {"toolUse": {...}} blocks and the SDK appends {"toolResult": {...}}
    blocks with the outcome.
    """
    calls: dict[str, dict[str, Any]] = {}
    order: list[str] = []
    for message in messages:
        for block in message.get("content", []) or []:
            if "toolUse" in block:
                use = block["toolUse"]
                key = use.get("toolUseId") or f"call-{len(order)}"
                calls[key] = {"name": use.get("name"), "input": use.get("input"), "status": "unknown"}
                order.append(key)
            elif "toolResult" in block:
                res = block["toolResult"]
                if res.get("toolUseId") in calls:
                    calls[res["toolUseId"]]["status"] = res.get("status", "unknown")
    return [calls[i] for i in order if i in calls]


def create_agent_app(
    agent_name: str,
    title: str,
    system_prompt: str,
    tools: Sequence[Callable],
) -> FastAPI:
    """Build the FastAPI app for one agent."""
    model = OpenAIModel(
        client_args={"base_url": f"{BIFROST_ENDPOINT}/v1", "api_key": "bifrost-internal"},
        model_id=MODEL_ALIAS,
    )
    tool_names = [_tool_name(t) for t in tools]
    app = FastAPI(title=title, version="1.0.0")

    @app.get("/health")
    def health():
        return {"status": "healthy", "agent": agent_name}

    @app.post("/invoke", response_model=InvokeResponse)
    def invoke(request: InvokeRequest, http_request: Request):
        # Continue the caller's trace if it sent a W3C traceparent header
        # (orchestrator -> specialist). Only a request that starts a new trace
        # names the trace after its agent.
        parent = propagate.extract(dict(http_request.headers))
        is_root = not trace.get_current_span(parent).get_span_context().is_valid

        with _tracer.start_as_current_span(f"{agent_name}.request", context=parent) as span:
            if is_root:
                span.set_attribute("langfuse.trace.name", agent_name)
            span.set_attribute("agent.name", agent_name)
            span.set_attribute("langfuse.trace.tags", [f"agent:{agent_name}"])
            span.set_attribute("langfuse.observation.input", request.query)
            span.set_attribute("langfuse.observation.metadata.agent", agent_name)
            span.set_attribute(
                "langfuse.observation.metadata.available_tools", json.dumps(tool_names)
            )

            # Fresh agent per request: no conversation history leaks between users.
            agent = Agent(
                name=agent_name,
                model=model,
                system_prompt=system_prompt,
                tools=list(tools),
                callback_handler=None,
                trace_attributes={
                    "agent.name": agent_name,
                    "langfuse.tags": [f"agent:{agent_name}"],
                },
            )
            try:
                # Strands runs tools on another thread, where the OpenTelemetry
                # context is empty. Pass it along so tools that call other
                # agents can keep the trace (see orchestrator_agent).
                result = agent(
                    request.query,
                    invocation_state={"otel_context": otel_context.get_current()},
                )
            except Exception as exc:  # surfaced to the caller as HTTP 500
                logger.error("Agent invocation failed: %s", exc)
                span.set_attribute("langfuse.observation.level", "ERROR")
                span.set_attribute("langfuse.observation.status_message", str(exc)[:500])
                raise HTTPException(status_code=500, detail=str(exc)) from exc

            answer = str(result).strip()
            tool_calls = _extract_tool_calls(agent.messages)
            span.set_attribute("langfuse.observation.output", answer)
            span.set_attribute(
                "langfuse.observation.metadata.tool_calls", json.dumps(tool_calls)
            )

            metrics = getattr(result, "metrics", None)
            usage = getattr(metrics, "accumulated_usage", None) or {}
            return InvokeResponse(
                response=answer,
                tool_calls=tool_calls,
                tokens_input=usage.get("inputTokens", 0),
                tokens_output=usage.get("outputTokens", 0),
            )

    return app
