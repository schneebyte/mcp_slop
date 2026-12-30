Code.require_file("support.ex", __DIR__)

defmodule Mcp.Transport.HTTPRulesTest do
  use ExUnit.Case, async: true

  alias Mcp.Transport.HTTP

  test "loopback origin policy" do
    for ok <- [
          "http://localhost",
          "http://localhost:3000",
          "https://127.0.0.1:8443",
          "http://127.1.2.3",
          "http://[::1]:9000"
        ] do
      assert HTTP.origin_allowed?(ok, :loopback), ok
    end

    for bad <- [
          "null",
          "http://evil.example",
          "http://localhost.evil.example",
          "file://",
          "http://127.0.0.1.evil.example",
          "ftp://localhost"
        ] do
      refute HTTP.origin_allowed?(bad, :loopback), bad
    end
  end

  test "explicit origin list compares scheme, host and port" do
    allowed = ["https://app.example.com"]
    assert HTTP.origin_allowed?("https://APP.example.com", allowed)
    assert HTTP.origin_allowed?("https://app.example.com:443", allowed)
    refute HTTP.origin_allowed?("http://app.example.com", allowed)
    refute HTTP.origin_allowed?("https://app.example.com:444", allowed)
    refute HTTP.origin_allowed?("null", allowed)
    assert HTTP.origin_allowed?("null", :any)
  end

  test "status mapping" do
    for code <- [-32700, -32600, -32602, -32020, -32021, -32022] do
      assert HTTP.status_for(%{"error" => %{"code" => code}}) == 400
    end

    assert HTTP.status_for(%{"error" => %{"code" => -32601}}) == 404
    assert HTTP.status_for(%{"error" => %{"code" => -32603}}) == 500
    assert HTTP.status_for(%{"error" => %{"code" => -32002}}) == 200
    assert HTTP.status_for(%{"result" => %{}}) == 200
  end

  test "init requires server" do
    assert_raise ArgumentError, fn -> HTTP.init([]) end
  end
end

defmodule Mcp.Transport.HTTPTest do
  use ExUnit.Case, async: false

  import Mcp.TransportTest.Support
  alias Mcp.TransportTest.Client

  @resource "http://127.0.0.1/mcp"

  defp start(plug_opts) do
    {:ok, _} = Application.ensure_all_started(:mcp_server)

    pid =
      start_supervised!(
        {Bandit,
         plug: {Mcp.Transport.HTTP, plug_opts}, ip: :loopback, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    port
  end

  setup context do
    opts =
      Keyword.merge(
        [server: server(self()), sse_after: 2_000, keepalive: 50],
        Map.get(context, :plug_opts, [])
      )

    %{port: start(opts)}
  end

  describe "JSON responses" do
    test "tools/call returns application/json", %{port: port} do
      resp = Client.post(port, call(1, "echo", %{"text" => "hi"}))
      assert resp.status == 200
      assert Client.header(resp, "content-type") =~ "application/json"
      assert %{"id" => 1} = body = Client.json(resp)
      assert text(body) == "hi"
    end

    test "discovery and per-request identity", %{port: port} do
      assert %{"result" => %{"supportedVersions" => ["2026-07-28"]}} =
               Client.json(Client.post(port, request(1, "server/discover")))

      assert text(Client.json(Client.post(port, call(2, "whoami", %{})))) == "anonymous|"
    end

    test "notification gets 202 with empty body", %{port: port} do
      resp =
        Client.post(port, %{
          "jsonrpc" => "2.0",
          "method" => "notifications/cancelled",
          "params" => %{"requestId" => 1}
        })

      assert resp.status == 202
      assert resp.body == ""
    end

    test "unknown method is 404 with -32601", %{port: port} do
      resp = Client.post(port, request(1, "nope/nothing"))
      assert resp.status == 404
      assert %{"error" => %{"code" => -32601}} = Client.json(resp)
    end

    test "unsupported version is 400 with -32022", %{port: port} do
      msg =
        request(1, "tools/list", %{}, %{"io.modelcontextprotocol/protocolVersion" => "1999-01-01"})

      headers = [
        {"content-type", "application/json"},
        {"accept", "application/json, text/event-stream"},
        {"mcp-protocol-version", "1999-01-01"},
        {"mcp-method", "tools/list"}
      ]

      resp = Client.post(port, msg, headers: headers)
      assert resp.status == 400
      assert %{"error" => %{"code" => -32022}} = Client.json(resp)
    end

    test "session id is ignored and never echoed", %{port: port} do
      resp =
        Client.post(port, call(1, "echo", %{"text" => "s"}),
          extra: [{"mcp-session-id", "abc"}, {"last-event-id", "5"}]
        )

      assert resp.status == 200
      assert Client.header(resp, "mcp-session-id") == nil
    end
  end

  describe "ingress rejection" do
    test "GET and DELETE are 405", %{port: port} do
      for method <- ["GET", "DELETE"] do
        resp = Client.request(port, method, "/mcp", [{"accept", "text/event-stream"}])
        assert resp.status == 405
        assert Client.header(resp, "allow") == "POST"
      end
    end

    test "foreign Origin is 403 before execution, loopback Origin allowed", %{port: port} do
      resp =
        Client.post(port, call(1, "slow", %{"ms" => 1}),
          extra: [{"origin", "http://evil.example"}]
        )

      assert resp.status == 403
      assert %{"error" => _} = body = Client.json(resp)
      refute Map.has_key?(body, "id")
      refute_received {:started, _, _}

      assert Client.post(port, call(2, "echo", %{"text" => "x"}),
               extra: [{"origin", "http://localhost:5173"}]
             ).status == 200
    end

    test "media type checks", %{port: port} do
      msg = call(1, "echo", %{"text" => "x"})
      mcp = Client.mcp_headers(msg)

      assert Client.post(port, msg,
               headers:
                 [{"content-type", "application/json"}, {"accept", "application/json"}] ++ mcp
             ).status == 406

      assert Client.post(port, msg,
               headers:
                 [
                   {"content-type", "text/plain"},
                   {"accept", "application/json, text/event-stream"}
                 ] ++ mcp
             ).status == 415

      assert Client.post(port, msg,
               headers:
                 [{"content-type", "application/json; charset=utf-8"}, {"accept", "*/*"}] ++ mcp
             ).status == 200
    end

    test "parse error and response bodies are 400", %{port: port} do
      resp =
        Client.post(port, "{oops",
          headers: [
            {"content-type", "application/json"},
            {"accept", "application/json, text/event-stream"}
          ]
        )

      assert resp.status == 400
      assert %{"error" => %{"code" => -32700}} = Client.json(resp)

      resp =
        Client.post(port, JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "result" => %{}}),
          headers: [
            {"content-type", "application/json"},
            {"accept", "application/json, text/event-stream"}
          ]
        )

      assert resp.status == 400
    end

    @tag plug_opts: [max_body: 100]
    test "oversized body is 413", %{port: port} do
      assert Client.post(port, call(1, "echo", %{"text" => String.duplicate("a", 500)})).status ==
               413
    end

    test "header mismatch is 400 -32020 and the handler never runs", %{port: port} do
      msg = call(7, "slow", %{"ms" => 1})

      headers = [
        {"content-type", "application/json"},
        {"accept", "application/json, text/event-stream"},
        {"mcp-protocol-version", "2026-07-28"},
        {"mcp-method", "tools/call"},
        {"mcp-name", "echo"}
      ]

      resp = Client.post(port, msg, headers: headers)
      assert resp.status == 400
      assert %{"id" => 7, "error" => %{"code" => -32020}} = Client.json(resp)

      no_version = Enum.reject(Client.mcp_headers(msg), &match?({"mcp-protocol-version", _}, &1))

      resp =
        Client.post(port, msg,
          headers:
            [
              {"content-type", "application/json"},
              {"accept", "application/json, text/event-stream"}
            ] ++ no_version
        )

      assert %{"error" => %{"code" => -32020}} = Client.json(resp)
      refute_received {:started, _, _}
    end

    test "Mcp-Param mirrors derived from the catalog", %{port: port} do
      msg = call(1, "echo", %{"text" => "x", "region" => "us-west1", "count" => 3})
      resp = Client.post(port, msg)
      assert resp.status == 400
      assert %{"error" => %{"code" => -32020}} = Client.json(resp)

      ok =
        Client.post(port, msg,
          extra: [{"mcp-param-region", "us-west1"}, {"Mcp-Param-Count", "3"}]
        )

      assert ok.status == 200

      wrong =
        Client.post(port, msg, extra: [{"mcp-param-region", "eu"}, {"mcp-param-count", "3"}])

      assert wrong.status == 400
    end
  end

  describe "SSE" do
    test "progress streams notifications then the final response", %{port: port} do
      resp = Client.post(port, call(5, "progress", %{"ms" => 50}, %{"progressToken" => "p"}))
      assert resp.status == 200
      assert Client.header(resp, "content-type") =~ "text/event-stream"
      assert Client.header(resp, "x-accel-buffering") == "no"

      events = Client.sse_events(resp.body)
      {notes, [final]} = Enum.split(events, -1)
      assert [_ | _] = notes

      assert Enum.all?(
               notes,
               &(&1["method"] == "notifications/progress" and &1["params"]["progressToken"] == "p")
             )

      assert %{"id" => 5} = final
      assert text(final) == "finished"
    end

    @tag plug_opts: [sse_after: 50]
    test "slow request switches to SSE with keep-alives", %{port: port} do
      resp = Client.post(port, call(6, "slow", %{"ms" => 300}))
      assert Client.header(resp, "content-type") =~ "text/event-stream"
      assert resp.body =~ ":\n\n"
      assert [%{"id" => 6} = final] = Client.sse_events(resp.body)
      assert text(final) == "slept"
    end

    test "disconnect cancels the exchange", %{port: port} do
      msg = call(8, "progress", %{"ms" => 30_000}, %{"progressToken" => "p"})

      {:ok, socket} =
        Client.open(
          port,
          "POST",
          "/mcp",
          [
            {"content-type", "application/json"},
            {"accept", "application/json, text/event-stream"}
          ] ++ Client.mcp_headers(msg),
          JSON.encode!(msg)
        )

      assert {:ok, _} = Client.read_until(socket, "", "notifications/progress")
      assert_receive {:started, "progress", worker}, 5_000
      mon = Process.monitor(worker)
      :gen_tcp.close(socket)
      assert_receive {:DOWN, ^mon, :process, _, _}, 5_000
    end

    test "concurrent streams stay separate", %{port: port} do
      parent = self()

      for i <- 1..5 do
        spawn_link(fn ->
          resp =
            Client.post(port, call(i, "progress", %{"ms" => 20}, %{"progressToken" => "t#{i}"}))

          send(parent, {:done, i, Client.sse_events(resp.body)})
        end)
      end

      for i <- 1..5 do
        assert_receive {:done, ^i, events}, 10_000
        token = "t#{i}"
        assert Enum.all?(Enum.drop(events, -1), &(&1["params"]["progressToken"] == token))
        assert %{"id" => ^i} = List.last(events)
      end
    end
  end

  describe "authorization" do
    @auth [
      resource: @resource,
      authorization_servers: ["https://auth.example.com"],
      scopes_supported: ["mcp:read", "mcp:write"],
      required_scopes: ["mcp:read"],
      scopes_for: &__MODULE__.scopes_for/2,
      verify: &__MODULE__.verify/1
    ]

    def verify("reader"),
      do: {:ok, %{subject: "alice", audience: @resource, scopes: ["mcp:read"]}}

    def verify("writer"),
      do: {:ok, %{subject: "bob", audience: @resource, scopes: ["mcp:read", "mcp:write"]}}

    def verify("other-aud"),
      do: {:ok, %{subject: "eve", audience: "https://elsewhere.example", scopes: ["mcp:read"]}}

    def verify(_), do: {:error, :invalid}

    def scopes_for("tools/call", %{"name" => "slow"}), do: ["mcp:write"]
    def scopes_for(_, _), do: []

    @tag plug_opts: [auth: @auth]
    test "serves protected resource metadata at well-known paths", %{port: port} do
      for path <- [
            "/.well-known/oauth-protected-resource/mcp",
            "/.well-known/oauth-protected-resource"
          ] do
        resp = Client.request(port, "GET", path, [])
        assert resp.status == 200

        assert %{"resource" => @resource, "authorization_servers" => ["https://auth.example.com"]} =
                 Client.json(resp)
      end
    end

    @tag plug_opts: [auth: @auth]
    test "missing token gets 401 challenge before execution", %{port: port} do
      resp = Client.post(port, call(1, "slow", %{"ms" => 1}))
      assert resp.status == 401
      challenge = Client.header(resp, "www-authenticate")

      assert challenge =~
               ~s(resource_metadata="http://127.0.0.1/.well-known/oauth-protected-resource/mcp")

      assert challenge =~ ~s(scope="mcp:read")
      refute_received {:started, _, _}
    end

    @tag plug_opts: [auth: @auth]
    test "invalid or wrong-audience tokens get 401 invalid_token", %{port: port} do
      for token <- ["garbage", "other-aud"] do
        resp =
          Client.post(port, call(1, "echo", %{"text" => "x"}),
            extra: [{"authorization", "Bearer " <> token}]
          )

        assert resp.status == 401
        assert Client.header(resp, "www-authenticate") =~ ~s(error="invalid_token")
      end
    end

    @tag plug_opts: [auth: @auth]
    test "valid token reaches the handler as principal and grants only", %{port: port} do
      resp =
        Client.post(port, call(1, "whoami", %{}), extra: [{"authorization", "Bearer reader"}])

      assert resp.status == 200
      assert text(Client.json(resp)) == "alice|mcp:read"
    end

    @tag plug_opts: [auth: @auth]
    test "insufficient scope gets 403 step-up challenge", %{port: port} do
      resp =
        Client.post(port, call(1, "slow", %{"ms" => 1}),
          extra: [{"authorization", "Bearer reader"}]
        )

      assert resp.status == 403
      challenge = Client.header(resp, "www-authenticate")
      assert challenge =~ ~s(error="insufficient_scope")
      assert challenge =~ ~s(scope="mcp:read mcp:write")
      refute_received {:started, _, _}

      assert Client.post(port, call(2, "slow", %{"ms" => 1}),
               extra: [{"authorization", "Bearer writer"}]
             ).status == 200
    end

    @tag plug_opts: [auth: @auth]
    test "token in query string is rejected", %{port: port} do
      resp =
        Client.post(port, call(1, "echo", %{"text" => "x"}),
          path: "/mcp?access_token=reader",
          extra: [{"authorization", "Bearer reader"}]
        )

      assert resp.status == 400
    end
  end
end
