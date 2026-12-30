defmodule Mcp.Handler do
  @moduledoc """
  Optional behaviour for application callbacks. Register a capture such as
  &Weather.handle/2 in a server entry. Only the runtime executes handlers.
  The SDK adds transport-independent result metadata and resultType.
  """
  @type context :: %{
          principal: String.t(),
          grants: [String.t()],
          capabilities: map(),
          progress: (number(), String.t() | nil -> :ok),
          resume: nil | %{state: term(), responses: map()}
        }
  @type outcome ::
          {:ok, map()}
          | {:error, integer(), String.t()}
          | {:input_required, map(), term()}
          | {:task, term()}
  @callback handle(map(), context()) :: outcome()
end
