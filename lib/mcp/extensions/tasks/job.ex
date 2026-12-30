defmodule Mcp.Extensions.Tasks.Job do
  @moduledoc """
  Implement `run(job, context)` for the backend. Work is at least once.
  Use `{context.task_id, context.revision}` to deduplicate external effects
  on recovery. Cancellation cannot undo committed effects.

  Return a tool result (including business errors), an RPC error, or
  `{:input_required, requests, json_state}` with fresh elicitation keys.
  On resume the original job is passed again and `context.resume` contains
  the saved state and all responses for that round. Validate submitted data
  against your application schema and verify URL completion independently.
  Never put credentials into forms or jobs.
  """
  @type context :: %{
          task_id: String.t(),
          revision: non_neg_integer(),
          principal: String.t(),
          grants: [String.t()],
          capabilities: map(),
          resume: nil | %{state: term(), responses: map()}
        }
  @callback run(term(), context()) ::
              {:ok, map()} | {:error, integer(), String.t()} | {:input_required, map(), term()}
end
