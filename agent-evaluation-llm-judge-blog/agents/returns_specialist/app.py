"""Returns specialist: scenario 2, the agent the orchestrator delegates to."""

import json
import logging
import os
from datetime import date

from agents.shared.otel_bootstrap import init_telemetry

AGENT_NAME = os.getenv("AGENT_NAME", "returns-specialist")

init_telemetry(service_name=os.getenv("OTEL_SERVICE_NAME", AGENT_NAME))

from strands import tool  # noqa: E402

from agents.shared.agent_runtime import create_agent_app  # noqa: E402
from agents.shared.store_data import ORDERS, RETURN_POLICY, TODAY  # noqa: E402

logging.basicConfig(level=logging.INFO)


@tool
def get_return_policy(category: str) -> str:
    """Get the return policy for a product category.

    Args:
        category: One of footwear, apparel, accessories, electronics.

    Returns:
        The return window, required condition and restocking fee as JSON.
    """
    policy = RETURN_POLICY.get(category.strip().lower())
    return json.dumps(policy or {"error": f"Unknown category {category}"})


@tool
def check_return_eligibility(order_id: str) -> str:
    """Check whether an order can still be returned and the refund amount.

    Args:
        order_id: The order number, for example "1001".

    Returns:
        Eligibility, days since delivery, and the refund amount as JSON.
    """
    order = ORDERS.get(order_id.strip().lstrip("#"))
    if not order:
        return json.dumps({"error": f"No order found with ID {order_id}"})
    if order["status"] != "delivered":
        return json.dumps({"order_id": order_id, "eligible": False,
                           "reason": f"Order is {order['status']}; it can be cancelled instead of returned."})
    policy = RETURN_POLICY[order["category"]]
    days = (date.fromisoformat(TODAY) - date.fromisoformat(order["delivered_on"])).days
    eligible = days <= policy["window_days"]
    refund = round(order["total"] * (1 - policy["restocking_fee_pct"] / 100), 2) if eligible else 0.0
    return json.dumps({"order_id": order_id, "category": order["category"], "eligible": eligible,
                       "days_since_delivery": days, "window_days": policy["window_days"],
                       "refund_amount": refund})


SYSTEM_PROMPT = (
    "You are a returns and refunds specialist for an outdoor gear store. "
    "Always check eligibility with check_return_eligibility when an order ID is given, "
    "and use get_return_policy for general policy questions. State the outcome, the "
    "refund amount and the next step in two or three sentences."
)

app = create_agent_app(
    agent_name=AGENT_NAME,
    title="Returns Specialist",
    system_prompt=SYSTEM_PROMPT,
    tools=[get_return_policy, check_return_eligibility],
)
