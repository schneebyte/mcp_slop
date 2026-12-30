defmodule Mcp.Core.Router do
  @moduledoc false
  alias Mcp.Core.Catalog

  @lists %{
    "tools/list" => {:tools, "tools"},
    "prompts/list" => {:prompts, "prompts"},
    "resources/list" => {:resources, "resources"},
    "resources/templates/list" => {:templates, "resourceTemplates"}
  }
  def route(c, %{method: "server/discover"}) do
    {:ok, %{"supportedVersions" => [Mcp.Core.version()], "capabilities" => c.capabilities}}
  end

  def route(c, %{method: m} = x) when is_map_key(@lists, m) do
    {kind, field} = @lists[m]
    group = Map.fetch!(c, kind)

    if map_size(group) > 0 or
         (kind in [:templates, :resources] and is_map(c.capabilities["resources"])) do
      values =
        for {_, entry} <- Enum.sort(group),
            value = Catalog.visible(c, kind, entry, x.ctx),
            do: value

      page(values, field, c.page_size, x)
    else
      unknown()
    end
  end

  def route(c, %{method: "tools/call", params: p, ctx: ctx}) do
    entry = c.tools[p["name"]]
    args = Map.get(p, "arguments", %{})

    cond do
      !Catalog.visible(c, :tools, entry, ctx) ->
        {:error, -32602, "Unknown tool"}

      !JSV.valid?(args, entry.input, cast: false) ->
        {:ok,
         %{
           "isError" => true,
           "content" => [%{"type" => "text", "text" => "Arguments do not match inputSchema"}]
         }}

      true ->
        {:invoke, entry.key, args}
    end
  end

  def route(c, %{method: "resources/read", params: p, ctx: ctx}) do
    entry = Catalog.resource(c, p["uri"])

    if Catalog.allowed?(entry, ctx),
      do: {:invoke, entry.key, Map.drop(p, ["requestState", "inputResponses"])},
      else: {:error, -32602, "Unknown resource"}
  end

  def route(c, %{method: "prompts/get", params: p, ctx: ctx}) do
    e = c.prompts[p["name"]]
    args = Map.get(p, "arguments", %{})

    cond do
      !Catalog.allowed?(e, ctx) ->
        {:error, -32602, "Unknown prompt"}

      Enum.any?(Map.get(e.definition, "arguments", []), fn arg ->
        arg["required"] == true and !Map.has_key?(args, arg["name"])
      end) ->
        {:error, -32602, "Missing prompt argument"}

      true ->
        {:invoke, e.key, args}
    end
  end

  def route(%{completion: true} = c, %{method: "completion/complete", params: p, ctx: ctx}) do
    target =
      case p["ref"] do
        %{"type" => "ref/prompt", "name" => name} -> c.prompts[name]
        %{"type" => "ref/resource", "uri" => uri} -> c.templates[uri] || Catalog.resource(c, uri)
        _ -> nil
      end

    if Catalog.allowed?(target, ctx),
      do: {:invoke, :completion, p},
      else: {:error, -32602, "Unknown reference"}
  end

  def route(%{subscriptions: true} = c, %{method: "subscriptions/listen", params: p, ctx: ctx}),
    do: Mcp.Core.Subscription.filter(c, p["notifications"], ctx)

  def route(c, x) do
    entry = c.methods[x.method]

    cond do
      !Catalog.allowed?(entry, x.ctx) ->
        unknown()

      entry[:capability_required] &&
          !is_map(get_in(x.ctx.capabilities, ["extensions", entry.extension])) ->
        {:missing, %{"extensions" => %{entry.extension => %{}}}}

      true ->
        {:invoke, entry.key, x.params}
    end
  end

  defp unknown, do: {:error, -32601, "Method not found"}

  defp page(values, field, size, x) do
    scope = {x.method, x.ctx.principal, Enum.sort(x.ctx.grants), values}
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(scope, [:deterministic]))

    cursor = fn i ->
      Base.url_encode64(:crypto.hash(:sha256, [digest, Integer.to_string(i)]), padding: false)
    end

    start =
      if token = x.params["cursor"] do
        Enum.find(size..length(values)//size, &(cursor.(&1) == token))
      else
        0
      end

    if is_nil(start) or (start > 0 and start >= length(values)) do
      {:error, -32602, "Invalid cursor"}
    else
      items = %{field => Enum.slice(values, start, size)}

      if start + size < length(values),
        do: {:ok, Map.put(items, "nextCursor", cursor.(start + size))},
        else: {:ok, items}
    end
  end
end
