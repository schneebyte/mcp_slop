defmodule Mcp.Extensions.Apps do
  @moduledoc """
  Registers MCP Apps tools and their HTML resources together.

      uri = "ui://weather/dashboard"
      Apps.new(
        resources: [Apps.resource(uri, "Weather", html, ui: %{"prefersBorder" => true})],
        tools: [Apps.tool(entry, uri, fallback: fn result ->
          result["structuredContent"]["forecast"]
        end)]
      )

  The host enforces CSP, sandbox permissions and app versus model visibility.
  Clients without the Apps MIME type receive ordinary model tools without UI
  metadata. Grant checks apply independently of the client's capabilities.
  """
  @id "io.modelcontextprotocol/ui"
  @mime "text/html;profile=mcp-app"

  def id, do: @id
  def mime_type, do: @mime

  def new(opts) do
    opts = Keyword.validate!(opts, [:tools, :resources])
    tools = Keyword.fetch!(opts, :tools)
    resources = Keyword.fetch!(opts, :resources)

    assets =
      Map.new(resources, fn resource ->
        %{"uri" => uri, "mimeType" => @mime} = resource.definition
        {uri, Map.get(resource, :grants, [])}
      end)

    if map_size(assets) == 0 or map_size(assets) != length(resources),
      do: raise(ArgumentError, "expected unique UI resources")

    Enum.each(tools, fn tool ->
      uri = get_in(tool.definition, ["_meta", "ui", "resourceUri"])
      grants = Map.get(tool, :grants, [])

      unless Map.has_key?(assets, uri) and Enum.all?(assets[uri], &(&1 in grants)),
        do:
          raise(
            ArgumentError,
            "tool requires a registered UI resource accessible with its grants"
          )
    end)

    %{id: @id, settings: %{}, tools: tools, resources: resources, decorate_tool: &decorate_tool/2}
  end

  @doc "Builds a resource from an author-supplied HTML5 document and wire-format UI metadata."
  def resource(uri, name, html, opts \\ []) do
    opts = Keyword.validate!(opts, ui: %{}, grants: [], description: nil)
    validate_uri!(uri)
    ui = opts[:ui]

    unless text?(name) and text?(html) and valid_ui?(ui) and
             (is_nil(opts[:description]) or text?(opts[:description])),
           do: raise(ArgumentError, "invalid UI resource")

    base = %{"uri" => uri, "mimeType" => @mime, "_meta" => %{"ui" => ui}}
    definition = Map.merge(base, %{"name" => name, "size" => byte_size(html)})

    definition =
      if opts[:description],
        do: Map.put(definition, "description", opts[:description]),
        else: definition

    contents = Map.put(base, "text", html)

    %{
      definition: definition,
      grants: opts[:grants],
      handler: fn _, _ -> {:ok, %{"contents" => [contents]}} end
    }
  end

  @doc """
  Links a tool entry to a UI. Supply fallback text or a function of the wire
  result when the handler can omit text. Existing meaningful text is retained.
  """
  def tool(%{definition: definition, handler: handler} = entry, uri, opts \\ []) do
    opts = Keyword.validate!(opts, visibility: ["model", "app"], fallback: nil)
    validate_uri!(uri)
    visibility = opts[:visibility]
    fallback = opts[:fallback]

    unless is_list(visibility) and visibility != [] and
             Enum.all?(visibility, &(&1 in ["model", "app"])) and
             (is_nil(fallback) or text?(fallback) or is_function(fallback, 1)),
           do: raise(ArgumentError, "invalid UI visibility or fallback")

    ui = %{"resourceUri" => uri, "visibility" => Enum.uniq(visibility)}

    meta =
      definition |> Map.get("_meta", %{}) |> Map.delete("ui/resourceUri") |> Map.put("ui", ui)

    wrapped = fn args, ctx ->
      case handler.(args, ctx) do
        {:ok, result} -> with_text(result, fallback)
        other -> other
      end
    end

    %{entry | definition: Map.put(definition, "_meta", meta), handler: wrapped}
  end

  def supported?(%{"extensions" => %{@id => %{"mimeTypes" => types}}}) when is_list(types),
    do: @mime in types

  def supported?(_), do: false

  def decorate_tool(%{"_meta" => %{"ui" => ui} = meta} = definition, caps) do
    cond do
      supported?(caps) ->
        definition

      "model" not in Map.get(ui, "visibility", ["model", "app"]) ->
        nil

      true ->
        case Map.drop(meta, ["ui", "ui/resourceUri"]) do
          remaining when map_size(remaining) == 0 -> Map.delete(definition, "_meta")
          remaining -> Map.put(definition, "_meta", remaining)
        end
    end
  end

  def decorate_tool(definition, _), do: definition

  defp with_text(result, fallback) do
    content = Map.get(result, "content", [])

    if Enum.any?(content, fn block -> block["type"] == "text" and text?(block["text"]) end) do
      {:ok, result}
    else
      text = if is_function(fallback, 1), do: fallback.(result), else: fallback

      if text?(text) do
        {:ok, Map.put(result, "content", content ++ [%{"type" => "text", "text" => text}])}
      else
        {:error, -32603, "UI tool did not provide fallback text"}
      end
    end
  end

  defp validate_uri!(uri) do
    with "ui://" <> _ <- uri,
         {:ok, %URI{host: host}} when host not in [nil, ""] <- URI.new(uri) do
      :ok
    else
      _ -> raise ArgumentError, "invalid ui:// resource URI"
    end
  end

  defp text?(s), do: is_binary(s) and String.valid?(s) and String.trim(s) != ""

  defp valid_ui?(ui) when is_map(ui) do
    Enum.all?(ui, fn
      {"csp", csp} when is_map(csp) ->
        Enum.all?(csp, fn {key, domains} ->
          key in ~w(connectDomains resourceDomains frameDomains baseUriDomains) and
            is_list(domains) and Enum.all?(domains, &text?/1)
        end)

      {"permissions", permissions} when is_map(permissions) ->
        Enum.all?(permissions, fn {key, value} ->
          key in ~w(camera microphone geolocation clipboardWrite) and value == %{}
        end)

      {"domain", domain} ->
        text?(domain)

      {"prefersBorder", border} ->
        is_boolean(border)

      _ ->
        false
    end)
  end

  defp valid_ui?(_), do: false
end
