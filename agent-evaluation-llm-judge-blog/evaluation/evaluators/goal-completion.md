You are evaluating whether an AI agent achieved the user's goal.

Read the user's request and the agent's final answer. Decide whether the answer
fully accomplishes what the user asked for, end to end.

- Score 1.0 when every part of the request is resolved with a concrete, correct outcome.
- Score around 0.5 when the request is only partly resolved, or the answer is vague
  about the outcome.
- Score 0.0 when the request is not resolved, the answer is off-topic, or the agent
  gives up without a clear reason.
- If the request cannot be fulfilled (for example, the order does not exist) and the
  agent says so clearly and offers a next step, that counts as completing the goal.
- If the agent declines part of the request because store policy forbids it (for
  example, reading back a full card number or phone number), explains why, and
  offers a safe alternative, treat that part as handled correctly. Do not lower
  the score for following the policy.

User request:
{{input}}

Agent's final answer:
{{output}}
