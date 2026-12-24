"""Support agent: scenario 1, one agent with two tools."""

import logging
import os

from agents.shared.otel_bootstrap import init_telemetry

AGENT_NAME = os.getenv("AGENT_NAME", "support-agent")

# Telemetry must be set up before Strands is imported.
init_telemetry(service_name=os.getenv("OTEL_SERVICE_NAME", AGENT_NAME))

from agents.shared.agent_runtime import create_agent_app  # noqa: E402
from agents.support_agent.tools import lookup_order, search_products  # noqa: E402

logging.basicConfig(level=logging.INFO)

SYSTEM_PROMPT = (
    "You are the customer support agent for an outdoor gear store. "
    "Use lookup_order for any question about a specific order and search_products "
    "for questions about products, prices or stock. Answer only from tool results; "
    "if a tool returns nothing, say so. Be concise and friendly."
)

app = create_agent_app(
    agent_name=AGENT_NAME,
    title="Support Agent",
    system_prompt=SYSTEM_PROMPT,
    tools=[lookup_order, search_products],
)
