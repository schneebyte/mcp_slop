defmodule Mcp.Extensions.Tasks do
  @moduledoc """
  Opt-in durable jobs for tools. Start a child under your application supervisor

      {Mcp.Extensions.Tasks.Backend, name: MyJobs, dir: "/var/lib/myapp/jobs", job: MyJob}

  and include `Mcp.Extensions.Tasks.new(MyJobs)` in the server extensions.
  A tool can then return `{:task, json_job}`. See `Mcp.Extensions.Tasks.Job`.

  The runtime checks per-request capability negotiation before creation,
  method dispatch and subscription filtering. Use a distinct verified principal
  per user. All grants held at creation are required for later access.
  """
  alias Mcp.Extensions.Tasks.Backend

  def new(backend) do
    methods =
      for operation <- [:get, :update, :cancel], into: %{} do
        {"tasks/#{operation}",
         %{
           capability_required: true,
           name_field: "taskId",
           handler: fn params, ctx -> request(backend, operation, params, ctx) end
         }}
      end

    %{
      id: "io.modelcontextprotocol/tasks",
      settings: %{},
      task_adapter: __MODULE__,
      backend: backend,
      methods: methods
    }
  end

  def create(backend, job, ctx),
    do:
      Backend.call(
        backend,
        {:create, job, scope(ctx), Map.get(ctx, :capabilities, %{}), ctx[:output_schema]}
      )

  @doc "Returns authorized, unexpired IDs for subscription acknowledgement or delivery."
  def filter(backend, ids, ctx) when is_list(ids) do
    case Backend.call(backend, {:filter, ids, scope(ctx)}) do
      ids when is_list(ids) -> ids
      _ -> []
    end
  end

  def filter(_, _, _), do: []

  def filter(ids, %{backend: backend} = ctx), do: filter(backend, ids, ctx)

  defp request(backend, operation, %{"taskId" => id} = params, ctx) when is_binary(id) do
    Backend.call(backend, {operation, id, scope(ctx), params["inputResponses"]})
  end

  defp request(_, _, _, _), do: {:error, -32602, "Invalid taskId"}

  defp scope(%{principal: principal, grants: grants})
       when is_binary(principal) and is_list(grants),
       do: {principal, grants}
end
