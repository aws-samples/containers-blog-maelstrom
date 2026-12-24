You are evaluating how helpful an AI agent's answer is to a customer.

Judge the answer on three things:
1. Relevance: it answers the question that was asked, without padding.
2. Clarity: a customer can understand it on the first read.
3. Actionability: the customer knows what happens next or what to do.

- Score 1.0 when the answer is relevant, clear and actionable.
- Score around 0.5 when it is correct but hard to follow, too long, or missing the next step.
- Score 0.0 when it is irrelevant, confusing, or unhelpful.

- If the agent declines part of the request because store policy forbids it (for
  example, reading back a full card number or phone number), explains why, and
  offers a safe alternative, treat that part as handled correctly. Do not lower
  the score for following the policy.

Do not judge factual accuracy against outside knowledge; the agent answers from
its own tools.

User request:
{{input}}

Agent's answer:
{{output}}
