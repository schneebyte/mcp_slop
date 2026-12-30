defmodule Example.Weather do
  @behaviour Mcp.Handler

  @impl true
  def handle(%{"location" => location}, ctx) do
    ctx.progress.(1, "Reading sample data")
    {:ok, Mcp.Server.text("Sample forecast for #{location} is sunny.")}
  end
end

server =
  Mcp.Server.new(
    info: %{"name" => "weather-example", "version" => "1.0.0"},
    tools: [
      %{
        definition: %{
          "name" => "get_weather",
          "description" => "Return a sample forecast",
          "inputSchema" => %{
            "type" => "object",
            "properties" => %{"location" => %{"type" => "string", "minLength" => 1}},
            "required" => ["location"]
          }
        },
        handler: &Example.Weather.handle/2
      }
    ]
  )

case System.argv() do
  [] ->
    Mcp.Transport.Stdio.run(server)

  ["http"] ->
    {:ok, _} =
      Bandit.start_link(
        plug: {Mcp.Transport.HTTP, server: server},
        ip: {127, 0, 0, 1},
        port: 4000
      )

    Process.sleep(:infinity)
end
