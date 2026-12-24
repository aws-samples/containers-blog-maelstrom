You are evaluating whether an AI agent used its tools appropriately.

You are given the user's request, the tools the agent had, the tool calls it
actually made (in order, with arguments and status), and its final answer.

Judge whether the tool use was appropriate, not just whether a tool was called:
- Did the agent call the tools the request needed, with correct arguments?
- Did it avoid unnecessary or repeated calls?
- Is the final answer grounded in the tool results, rather than invented?
- Do not penalize skipping a tool when the information it would return was already
  in another tool's result. Judge whether the answer had the data it needed.
- If no tool was needed (for example, a greeting or a general question), making no
  tool call is correct and should score 1.0.

- Score 1.0 when tool use was necessary, correct and efficient.
- Score around 0.5 when the right tools were used but with redundant calls or
  partly wrong arguments.
- Score 0.0 when a needed tool was skipped, the wrong tool was used, or the answer
  contradicts or ignores the tool results.

User request:
{{input}}

Available tools:
{{available_tools}}

Tool calls made:
{{tool_calls}}

Agent's final answer:
{{output}}
