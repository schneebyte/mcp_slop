defmodule Mcp.IntegrationTest do
  use ExUnit.Case, async: true
  alias Mcp.{Server, Runtime, Wire}
  alias Mcp.Extensions.{Tasks, Skills, Apps}
  @tasks "io.modelcontextprotocol/tasks"

  defp tool(handler),
    do: %{
      definition: %{"name" => "get_weather", "inputSchema" => %{"type" => "object"}},
      handler: handler
    }

  defp run(server, method, params \\ %{}, ext \\ %{}, opts \\ []) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => %{"extensions" => ext}
    }

    request = %{
      "jsonrpc" => "2.0",
      "id" => 42,
      "method" => method,
      "params" => Map.put(params, "_meta", meta)
    }

    assert {:reply, reply} = Runtime.run(server, request, opts)
    reply
  end

  test "upstream requests work in any order and match the pinned result schemas" do
    s = Server.new(tools: [tool(fn args, _ -> {:ok, Server.text(args["location"])} end)])

    for fixture <- ~w(call-tool-request list-tools-request server-discover-request) do
      {:ok, m} = File.read!("test/fixtures/#{fixture}.json") |> Wire.decode()
      assert {:reply, %{"result" => r, "id" => id}} = Runtime.run(s, m)
      assert id == m["id"]
      assert Wire.valid?(m["method"], :result, r)
    end
  end

  test "Skills and Apps share resources while UI capabilities vary per request" do
    md = "---\nname: weather\ndescription: Check weather\n---\nHello"
    skill = "skill://weather/SKILL.md"
    uri = "ui://weather/app"
    skills = Skills.new([%{uri: skill, files: %{"SKILL.md" => md}}])
    ui = Apps.tool(tool(fn _, _ -> {:ok, %{"content" => []}} end), uri, fallback: "Sunny")

    apps =
      Apps.new(
        resources: [Apps.resource(uri, "Weather", "<!doctype html><body>Hi</body>")],
        tools: [ui]
      )

    server = Server.new(extensions: [skills, apps])

    assert %{"result" => %{"capabilities" => %{"extensions" => ext}}} =
             run(server, "server/discover")

    assert Map.has_key?(ext, Skills.id()) and Map.has_key?(ext, Apps.id())

    assert %{"result" => %{"skill" => %{"resources" => [_]}, "ttlMs" => 0}} =
             run(server, "skills/get", %{"uri" => skill})

    assert %{"result" => %{"contents" => [%{"text" => ^md}]}} =
             run(server, "resources/read", %{"uri" => skill})

    assert %{"result" => %{"contents" => [%{"mimeType" => "text/html;profile=mcp-app"}]}} =
             run(server, "resources/read", %{"uri" => uri})

    caps = %{Apps.id() => %{"mimeTypes" => [Apps.mime_type()]}}

    assert %{"result" => %{"tools" => [%{"_meta" => %{"ui" => %{"resourceUri" => ^uri}}}]}} =
             run(server, "tools/list", %{}, caps)

    assert %{"result" => %{"tools" => [plain]}} = run(server, "tools/list")
    refute plain["_meta"]

    assert %{"result" => %{"content" => [%{"text" => "Sunny"}]}} =
             run(server, "tools/call", %{"name" => "get_weather"})
  end

  @tag :tmp_dir
  test "durable task crosses exchanges, authorizes poll and subscription, and publishes completion",
       %{tmp_dir: dir} do
    owner = self()

    job = fn _, _ ->
      send(owner, {:started, self()})

      receive do
        :finish -> {:ok, Server.text("done")}
      end
    end

    backend = start_supervised!({Tasks.Backend, dir: dir, job: job})

    server =
      Server.new(
        extensions: [Tasks.new(backend)],
        subscriptions: true,
        tools: [tool(fn args, _ -> {:task, args} end)]
      )

    params = %{"name" => "get_weather"}
    caps = %{@tasks => %{}}
    assert %{"error" => %{"code" => -32021}} = run(server, "tools/call", params)

    assert %{"result" => %{"resultType" => "task", "taskId" => id}} =
             run(server, "tools/call", params, caps)

    assert_receive {:started, worker}, 2000

    assert %{"result" => %{"status" => "working"}} =
             run(server, "tasks/get", %{"taskId" => id}, caps)

    assert %{"error" => %{"code" => -32021}} = run(server, "tasks/get", %{"taskId" => id})

    assert %{"error" => %{"code" => -32602}} =
             run(server, "tasks/get", %{"taskId" => id}, caps, principal: "other")

    ref = make_ref()

    sub =
      Task.async(fn ->
        run(
          server,
          "subscriptions/listen",
          %{"notifications" => %{"taskIds" => [id, "invalid"]}},
          caps,
          cancel_ref: ref,
          emit: fn msg ->
            send(owner, msg)
            :ok
          end
        )
      end)

    assert_receive %{
                     "method" => "notifications/subscriptions/acknowledged",
                     "params" => %{"notifications" => %{"taskIds" => [^id]}}
                   },
                   2000

    send(worker, :finish)

    assert_receive %{
                     "method" => "notifications/tasks",
                     "params" => %{"status" => "completed", "taskId" => ^id}
                   },
                   2000

    send(sub.pid, {:close, ref})
    Task.await(sub)

    assert %{
             "result" => %{
               "resultType" => "complete",
               "status" => "completed",
               "result" => %{"content" => [_]}
             }
           } = run(server, "tasks/get", %{"taskId" => id}, caps)
  end
end
