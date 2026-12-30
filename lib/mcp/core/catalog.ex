defmodule Mcp.Core.Catalog do
  @moduledoc "Immutable protocol declarations. Handler keys point into the shell."
  defstruct [
    :info,
    :task_extension,
    :capabilities,
    :page_size,
    :subscriptions,
    :completion,
    :decorators,
    tools: %{},
    prompts: %{},
    resources: %{},
    templates: %{},
    methods: %{}
  ]

  @type t :: %__MODULE__{}

  def allowed?(nil, _), do: false
  def allowed?(entry, ctx), do: Enum.all?(Map.get(entry, :grants, []), &(&1 in ctx.grants))

  def resource(catalog, uri) do
    catalog.resources[uri] ||
      catalog.templates
      |> Enum.sort()
      |> Enum.find_value(fn {_, entry} ->
        if entry.match.(uri), do: entry
      end)
  end

  def visible(catalog, :tools, entry, ctx) do
    if allowed?(entry, ctx) do
      Enum.reduce_while(catalog.decorators, entry.definition, fn decorate, defn ->
        case decorate.(defn, ctx.capabilities) do
          nil -> {:halt, nil}
          data -> {:cont, data}
        end
      end)
    end
  end

  def visible(_, _, entry, ctx), do: if(allowed?(entry, ctx), do: entry.definition)
end
