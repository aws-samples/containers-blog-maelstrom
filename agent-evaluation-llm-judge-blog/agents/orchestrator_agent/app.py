"""Orchestrator agent: scenario 2, front desk that delegates returns questions.

Delegation is a plain tool call over HTTP to the returns specialist. The tool
re-attaches the request's trace context (Strands runs tools on a worker thread)
and httpx instrumentation sends the W3C traceparent header, so the
specialist's spans join the orchestrator's trace:

  orchestrator-agent.request          <- scored as orchestrator-agent
    └── invoke_agent orchestrator-agent
          └── execute_tool ask_returns_specialist
    └── returns-specialist.request       <- scored as returns-specialist
          └── invoke_agent returns-specialist
"""

import logging
import os

from agents.shared.otel_bootstrap import init_telemetry

AGENT_NAME = os.getenv("AGENT_NAME", "orchestrator-agent")

init_telemetry(service_name=os.getenv("OTEL_SERVICE_NAME", AGENT_NAME))

import httpx  # noqa: E402
from opentelemetry import context as otel_context  # noqa: E402
from strands import ToolContext, tool  # noqa: E402

from agents.shared.agent_runtime import create_agent_app  # noqa: E402
from agents.support_agent.tools import lookup_order  # noqa: E402

logging.basicConfig(level=logging.INFO)

SPECIALIST_URL = os.getenv("SPECIALIST_URL", "http://returns-specialist.agents:8080")


@tool(context=True)
def ask_returns_specialist(question: str, tool_context: ToolContext) -> str:
    """Delegate a return, refund or exchange question to the returns specialist.

    Args:
        question: The customer's question, including any order ID.

    Returns:
        The specialist's answer.
    """
    # Re-attach the caller's trace context so httpx sends a traceparent that
    # links the specialist's spans into this trace.
    ctx = tool_context.invocation_state.get("otel_context")
    token = otel_context.attach(ctx) if ctx is not None else None
    try:
        resp = httpx.post(f"{SPECIALIST_URL}/invoke", json={"query": question}, timeout=120)
        resp.raise_for_status()
        return resp.json()["response"]
    finally:
        if token is not None:
            otel_context.detach(token)


SYSTEM_PROMPT = (
    "You are the front-desk assistant for an outdoor gear store. "
    "For order status questions use lookup_order. For anything about returns, "
    "refunds or exchanges, delegate to ask_returns_specialist and pass the order ID. "
    "Combine the results into one short, clear answer for the customer."
)

app = create_agent_app(
    agent_name=AGENT_NAME,
    title="Orchestrator Agent",
    system_prompt=SYSTEM_PROMPT,
    tools=[lookup_order, ask_returns_specialist],
)
