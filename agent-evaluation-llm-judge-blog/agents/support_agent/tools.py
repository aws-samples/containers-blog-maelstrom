"""Tools for the support agent (scenario 1): order lookup and product search."""

import json

from strands import tool

from agents.shared.store_data import ORDERS, PRODUCTS


@tool
def lookup_order(order_id: str) -> str:
    """Look up an order by its order ID and return its status and items.

    Args:
        order_id: The order number, for example "1002".

    Returns:
        The order record as JSON, or an error if the order does not exist.
    """
    order = ORDERS.get(order_id.strip().lstrip("#"))
    if not order:
        return json.dumps({"error": f"No order found with ID {order_id}"})
    return json.dumps(order)


@tool
def search_products(query: str) -> str:
    """Search the product catalog by keyword.

    Args:
        query: Keywords such as "running shoe" or "rain jacket".

    Returns:
        Matching products as JSON, with price and the sizes in stock.
    """
    words = [w for w in query.lower().split() if len(w) > 2]
    matches = [
        p for p in PRODUCTS
        if any(w in p["name"].lower() or w in p["tags"] for w in words)
    ]
    return json.dumps(matches or {"result": "No matching products"})
