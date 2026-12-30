defmodule Mcp.Core.Subscription do
  @moduledoc false
  alias Mcp.Core.Catalog

  @lists %{
    "notifications/resources/list_changed" => "resourcesListChanged",
    "notifications/tools/list_changed" => "toolsListChanged",
    "notifications/prompts/list_changed" => "promptsListChanged"
  }

  def filter(c, requested, ctx) do
    ids = Map.get(requested, "taskIds", [])

    cond do
      not is_list(ids) or not Enum.all?(ids, &is_binary/1) ->
        {:error, -32602, "Invalid taskIds"}

      ids != [] and c.task_extension != nil and
          !is_map(get_in(ctx.capabilities, ["extensions", c.task_extension])) ->
        {:missing, %{"extensions" => %{c.task_extension => %{}}}}

      true ->
        allowed =
          for name <- ~w(tools prompts resources),
              c.capabilities[name],
              key = name <> "ListChanged",
              requested[key] == true,
              into: %{},
              do: {key, true}

        uris =
          Enum.filter(Map.get(requested, "resourceSubscriptions", []), fn uri ->
            Catalog.allowed?(Catalog.resource(c, uri), ctx)
          end)

        allowed =
          if uris == [], do: allowed, else: Map.put(allowed, "resourceSubscriptions", uris)

        {:listen, allowed, ids}
    end
  end

  def matches?(filter, %{"method" => m} = event) do
    case m do
      "notifications/resources/updated" ->
        get_in(event, ["params", "uri"]) in Map.get(filter, "resourceSubscriptions", [])

      "notifications/tasks" ->
        get_in(event, ["params", "taskId"]) in Map.get(filter, "taskIds", [])

      _ ->
        filter[@lists[m]] == true
    end
  end

  def matches?(_, _), do: false

  def tag(params, id) do
    Map.put(
      params,
      "_meta",
      Map.put(Map.get(params, "_meta", %{}), "io.modelcontextprotocol/subscriptionId", id)
    )
  end
end
