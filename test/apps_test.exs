defmodule Mcp.Extensions.AppsTest do
  use ExUnit.Case, async: true

  alias Mcp.Extensions.Apps
  alias Mcp.Core.Catalog

  @uri "ui://weather/dashboard"
  @html "<!doctype html><html><title>Weather</title><body>Forecast</body></html>"
  @ui %{
    "csp" => %{"connectDomains" => ["https://weather.example"]},
    "permissions" => %{"geolocation" => %{}},
    "prefersBorder" => true
  }
  @caps %{
    "extensions" => %{
      "io.modelcontextprotocol/ui" => %{"mimeTypes" => ["text/html;profile=mcp-app"]}
    }
  }
  @ctx %{capabilities: @caps, grants: []}

  defp entry(result) do
    %{
      definition: %{
        "name" => "forecast",
        "inputSchema" => %{"type" => "object"},
        "_meta" => %{"other" => "kept"}
      },
      handler: fn _, _ -> result end
    }
  end

  defp asset, do: Apps.resource(@uri, "Weather", @html, ui: @ui)

  test "resource metadata survives server compilation and appears on the actual HTML" do
    ext = Apps.new(resources: [asset()], tools: [])
    server = Mcp.Server.new(extensions: [ext])
    assert server.catalog.capabilities["extensions"][Apps.id()] == %{}
    resource = Catalog.resource(server.catalog, @uri)
    assert resource.definition["_meta"] == %{"ui" => @ui}
    assert resource.definition["mimeType"] == "text/html;profile=mcp-app"

    assert {:ok, %{"contents" => [content]}} =
             server.handlers[resource.key].(%{"uri" => @uri}, @ctx)

    assert content == %{
             "uri" => @uri,
             "mimeType" => Apps.mime_type(),
             "text" => @html,
             "_meta" => %{"ui" => @ui}
           }
  end

  test "each listing rechecks MIME support and keeps unrelated metadata" do
    tool =
      Apps.tool(entry({:ok, %{"structuredContent" => %{"summary" => "Sunny"}}}), @uri,
        fallback: fn result -> result["structuredContent"]["summary"] end
      )

    server = Mcp.Server.new(extensions: [Apps.new(resources: [asset()], tools: [tool])])
    compiled = server.catalog.tools["forecast"]

    assert Catalog.visible(server.catalog, :tools, compiled, @ctx)["_meta"]["ui"] ==
             %{"resourceUri" => @uri, "visibility" => ["model", "app"]}

    for caps <- [
          %{},
          %{"extensions" => %{Apps.id() => %{"mimeTypes" => ["text/html"]}}},
          %{"extensions" => %{Apps.id() => %{"mimeTypes" => Apps.mime_type()}}}
        ] do
      ctx = %{@ctx | capabilities: caps}

      assert Catalog.visible(server.catalog, :tools, compiled, ctx)["_meta"] == %{
               "other" => "kept"
             }
    end

    for caps <- [@caps, %{}] do
      assert {:ok,
              %{
                "content" => [%{"type" => "text", "text" => "Sunny"}],
                "structuredContent" => %{"summary" => "Sunny"}
              }} =
               server.handlers[compiled.key].(%{}, %{@ctx | capabilities: caps})
    end
  end

  test "app-only helpers are available to hosts and hidden from unsupported clients" do
    tool = Apps.tool(entry({:ok, Mcp.Server.text("Updated")}), @uri, visibility: ["app"])
    assert Apps.decorate_tool(tool.definition, @caps) == tool.definition
    assert Apps.decorate_tool(tool.definition, %{}) == nil
    ordinary = entry(nil).definition
    assert Apps.decorate_tool(ordinary, @caps) == ordinary
  end

  test "preserves existing text, image blocks and non-result outcomes" do
    result = Mcp.Server.text("Original")

    tool =
      Apps.tool(entry({:ok, result}), @uri, fallback: fn _ -> flunk("unexpected fallback") end)

    assert {:ok, ^result} = tool.handler.(%{}, @ctx)
    image = %{"type" => "image", "mimeType" => "image/png", "data" => "AA=="}
    tool = Apps.tool(entry({:ok, %{"content" => [image]}}), @uri, fallback: "Forecast")
    assert {:ok, %{"content" => [^image, %{"text" => "Forecast"}]}} = tool.handler.(%{}, @ctx)

    for outcome <- [{:task, "work"}, {:error, -32602, "Invalid"}, {:input_required, %{}, 1}] do
      assert Apps.tool(entry(outcome), @uri).handler.(%{}, @ctx) == outcome
    end

    assert {:error, -32603, _} = Apps.tool(entry({:ok, %{}}), @uri).handler.(%{}, @ctx)
  end

  test "rejects broken links, invalid UI declarations and inaccessible assets" do
    tool = Apps.tool(entry(nil), @uri)
    other = Apps.resource("ui://other", "Other", @html)
    private = Apps.resource(@uri, "Weather", @html, grants: ["weather"])

    for assets <- [[], [other], [private], [asset(), asset()]] do
      assert_raise ArgumentError, fn -> Apps.new(resources: assets, tools: [tool]) end
    end

    assert_raise ArgumentError, fn -> Apps.resource("https://example.com", "Weather", @html) end
    assert_raise ArgumentError, fn -> Apps.tool(entry(nil), @uri, visibility: ["unknown"]) end

    for ui <- [
          %{"permissions" => %{"camera" => true}},
          %{"csp" => %{"connectDomains" => "*"}},
          %{"prefersBorder" => 1}
        ] do
      assert_raise ArgumentError, fn -> Apps.resource(@uri, "Weather", @html, ui: ui) end
    end
  end
end
