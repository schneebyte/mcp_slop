defmodule Mcp.Server do
  @moduledoc """
  Compiles declarations into an immutable catalog and a separate handler table.
  Handlers take (arguments, context). See README for the context and result forms.
  """
  alias Mcp.Core.Catalog
  alias Mcp.Wire
  defstruct [:catalog, :handlers, :secret, :backend, :topic, :task_adapter]
  @type t :: %__MODULE__{}
  @fields [
    tools: {"Tool", "name"},
    resources: {"Resource", "uri"},
    templates: {"ResourceTemplate", "uriTemplate"},
    prompts: {"Prompt", "name"}
  ]
  @meta_schema JSV.build!(%{"$ref" => "https://json-schema.org/draft/2020-12/schema"})

  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    opts =
      Keyword.validate!(opts,
        info: %{"name" => "mcp_server", "version" => "0.1.0"},
        tools: [],
        resources: [],
        templates: [],
        prompts: [],
        completion: nil,
        extensions: [],
        page_size: 100,
        subscriptions: false,
        secret: nil,
        topic: :default
      )

    unless is_nil(opts[:completion]) or is_function(opts[:completion], 2),
      do: raise(ArgumentError, "Expected completion function of arity 2")

    exts = opts[:extensions]

    tasks =
      case Enum.filter(exts, &Map.has_key?(&1, :task_adapter)) do
        [] -> %{}
        [descriptor] -> descriptor
        _ -> raise ArgumentError, "Conflicting task adapters"
      end

    settings = unique!(for x <- exts, do: {x.id, x.settings})

    methods =
      for x <- exts, {name, entry} <- Map.get(x, :methods, %{}) do
        if name in Wire.methods(), do: raise(ArgumentError, "Reserved method #{name}")
        {name, Map.put(entry, :extension, x.id)}
      end

    unless is_integer(opts[:page_size]) and opts[:page_size] > 0 and
             is_boolean(opts[:subscriptions]),
           do: raise(ArgumentError, "Invalid page_size or subscriptions")

    unless is_nil(opts[:secret]) or (is_binary(opts[:secret]) and byte_size(opts[:secret]) == 32),
      do: raise(ArgumentError, "Expected 32 byte secret")

    unless match?(%{"name" => n, "version" => v} when is_binary(n) and is_binary(v), opts[:info]),
      do: raise(ArgumentError, "Expected server name and version")

    unless Enum.all?(settings, fn {id, s} ->
             is_binary(id) and String.contains?(id, "/") and is_map(s)
           end),
           do: raise(ArgumentError, "Invalid extension descriptor")

    groups =
      for {kind, {type, key}} <- @fields do
        entries = opts[kind] ++ Enum.flat_map(exts, &Map.get(&1, kind, []))

        pairs =
          for e <- entries do
            unless Wire.valid?(type, e.definition),
              do: raise(ArgumentError, "Invalid #{type} definition")

            if kind == :templates and !is_function(e[:match], 1),
              do: raise(ArgumentError, "Template requires :match")

            {Map.fetch!(e.definition, key), prepare(kind, e)}
          end

        {kind, unique!(pairs)}
      end

    groups = [{:methods, unique!(methods)} | groups]

    handlers =
      for {kind, entries} <- groups, {key, e} <- entries, into: %{} do
        unless is_function(e.handler, 2), do: raise(ArgumentError, "Invalid handler #{key}")
        {{kind, key}, e.handler}
      end

    handlers =
      if opts[:completion], do: Map.put(handlers, :completion, opts[:completion]), else: handlers

    data =
      for {kind, entries} <- groups, into: %{} do
        {kind,
         Map.new(entries, fn {key, e} ->
           {key, e |> Map.delete(:handler) |> Map.put(:key, {kind, key})}
         end)}
      end

    sub = opts[:subscriptions]

    capabilities =
      %{}
      |> add("tools", data.tools != %{}, %{"listChanged" => sub})
      |> add("prompts", data.prompts != %{}, %{"listChanged" => sub})
      |> add("resources", data.resources != %{} or data.templates != %{}, %{
        "listChanged" => sub,
        "subscribe" => sub
      })
      |> add("completions", is_function(opts[:completion], 2), %{})
      |> add("extensions", settings != %{}, settings)

    catalog =
      struct!(
        Catalog,
        Map.merge(data, %{
          info: opts[:info],
          task_extension: tasks[:id],
          page_size: opts[:page_size],
          capabilities: capabilities,
          subscriptions: sub,
          completion: is_function(opts[:completion], 2),
          decorators: for(x <- exts, x[:decorate_tool], do: x.decorate_tool)
        })
      )

    %__MODULE__{
      catalog: catalog,
      handlers: handlers,
      secret: opts[:secret],
      topic: opts[:topic],
      backend: tasks[:backend],
      task_adapter: tasks[:task_adapter]
    }
  end

  defp add(map, k, true, v), do: Map.put(map, k, v)
  defp add(map, _, false, _), do: map

  defp unique!(pairs) do
    map = Map.new(pairs)
    if map_size(map) != length(pairs), do: raise(ArgumentError, "Duplicate registration")
    map
  end

  defp prepare(:tools, entry) do
    entry
    |> Map.put(:input, compile!(entry.definition["inputSchema"]))
    |> Map.put(:output, compile!(entry.definition["outputSchema"]))
  end

  defp prepare(_, entry), do: entry
  defp compile!(nil), do: nil

  defp compile!(schema) do
    unless schema["$schema"] in [nil, "https://json-schema.org/draft/2020-12/schema"],
      do: raise(ArgumentError, "Unsupported JSON Schema dialect")

    unless JSV.valid?(schema, @meta_schema, cast: false),
      do: raise(ArgumentError, "Invalid JSON Schema")

    JSV.build!(schema)
  end

  def text(value) when is_binary(value),
    do: %{"content" => [%{"type" => "text", "text" => value}]}
end
