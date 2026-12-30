defmodule Mcp.CoreTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Mcp.{Core, Runtime, Server, Wire}

  @version "io.modelcontextprotocol/protocolVersion"
  @caps "io.modelcontextprotocol/clientCapabilities"
  @form %{
    "method" => "elicitation/create",
    "params" => %{
      "message" => "Proceed?",
      "requestedSchema" => %{
        "type" => "object",
        "properties" => %{"approved" => %{"type" => "boolean"}},
        "required" => ["approved"]
      }
    }
  }
  defp request(method, params \\ %{}, caps \\ %{}) do
    meta = %{@version => "2026-07-28", @caps => caps}

    %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => Map.put(params, "_meta", meta)
    }
  end

  defp tool(name, handler) do
    %{definition: %{"name" => name, "inputSchema" => %{"type" => "object"}}, handler: handler}
  end

  defp rpc(server, msg, opts \\ []) do
    assert {:reply, reply} = Runtime.run(server, msg, opts)
    assert JSON.decode!(JSON.encode!(reply)) == reply
    reply
  end

  test "envelopes, required metadata and version errors" do
    server = Server.new()
    msg = request("server/discover")
    assert {:error, %{"error" => %{"code" => -32700}}} = Wire.decode("{")
    assert {:error, %{"error" => %{"code" => -32600}}} = Wire.decode("[]")
    assert %{"error" => %{"code" => -32602}} = rpc(server, put_in(msg, ["params", "_meta"], %{}))

    assert %{"error" => %{"code" => -32022, "data" => %{"supported" => ["2026-07-28"]}}} =
             rpc(server, put_in(msg, ["params", "_meta", @version], "2025-11-25"))

    assert %{"error" => %{"code" => -32601}} = rpc(server, request("initialize"))
    assert :no_reply = Runtime.run(server, Map.delete(msg, "id"))

    assert %{
             "result" => %{
               "supportedVersions" => ["2026-07-28"],
               "ttlMs" => 0,
               "cacheScope" => "private"
             }
           } = rpc(server, msg)
  end

  property "replay is deterministic and cancelled exchanges discard late outcomes" do
    c = Server.new(tools: [tool("test", fn _, _ -> flunk("I/O in core") end)]).catalog

    check all(id <- one_of([integer(), string(:printable)]), n <- positive_integer()) do
      msg =
        request("tools/call", %{"name" => "test"})
        |> Map.put("id", id)
        |> put_in(["params", "_meta", "progressToken"], id)

      assert {x, [{:invoke, ref, {{:tools, "test"}, %{}}}]} = Core.start(c, %{}, msg)
      event = {:progress, ref, n, "update"}
      assert {y, [{:notify, _}]} = Core.step(c, x, event)
      assert Core.step(c, x, event) == Core.step(c, x, event)
      assert {^y, []} = Core.step(c, y, event)
      assert {z, [{:stop_work, ^ref}]} = Core.step(c, y, :cancel)
      assert {^z, []} = Core.step(c, z, {:outcome, ref, {:ok, Server.text("late")}})
      assert {^z, []} = Core.step(c, z, event)
    end
  end

  test "authorization, stable pagination and cursor scope" do
    f = fn _, _ -> {:ok, Server.text("ok")} end

    s =
      Server.new(
        tools: [tool("z", f), tool("a", f), Map.put(tool("b", f), :grants, ["staff"])],
        page_size: 1
      )

    assert %{"result" => %{"tools" => [%{"name" => "a"}], "nextCursor" => token}} =
             rpc(s, request("tools/list"))

    msg = request("tools/list", %{"cursor" => token})
    assert %{"result" => %{"tools" => [%{"name" => "z"}]}} = rpc(s, msg)
    assert %{"error" => %{"code" => -32602}} = rpc(s, msg, grants: ["staff"])
    assert %{"error" => %{"code" => -32602}} = rpc(s, request("tools/call", %{"name" => "b"}))
    assert_raise ArgumentError, fn -> Server.new(tools: [tool("a", f), tool("a", f)]) end
  end

  test "tool validation, invalid output and worker failures remain distinct" do
    e = tool("bad", fn _, _ -> {:ok, Server.text("missing output")} end)
    shape = %{"type" => "object", "required" => ["key"]}

    e = %{
      e
      | definition: Map.merge(e.definition, %{"inputSchema" => shape, "outputSchema" => shape})
    }

    s =
      Server.new(
        tools: [
          e,
          tool("raise", fn _, _ -> raise "private" end),
          tool("sleep", fn _, _ -> Process.sleep(:infinity) end)
        ]
      )

    assert %{"result" => %{"isError" => true}} = rpc(s, request("tools/call", %{"name" => "bad"}))

    for name <- ~w(bad raise sleep) do
      reply =
        rpc(s, request("tools/call", %{"name" => name, "arguments" => %{"key" => 1}}),
          timeout: 50
        )

      assert reply["error"]["code"] == -32603
      refute inspect(reply) =~ "private"
    end
  end

  test "MRTR resumes with a new ID on a different instance and validates identity, arguments, state and form" do
    e =
      tool("ask", fn _, ctx ->
        case ctx.resume do
          nil ->
            {:input_required, %{"question" => @form}, "step-2"}

          %{state: "step-2", responses: %{"question" => %{"action" => "accept"}}} ->
            {:ok, Server.text("yes")}
        end
      end)

    opts = [secret: :crypto.strong_rand_bytes(32), tools: [e]]
    s = Server.new(opts)
    msg = request("tools/call", %{"name" => "ask"}, %{"elicitation" => %{}})

    assert %{"result" => %{"resultType" => "input_required", "requestState" => token}} =
             rpc(s, msg)

    assert %{"error" => %{"code" => -32021}} =
             rpc(s, put_in(msg, ["params", "_meta", @caps], %{}))

    retry_msg =
      msg
      |> Map.put("id", 2)
      |> put_in(["params", "requestState"], token)
      |> put_in(["params", "inputResponses"], %{
        "question" => %{"action" => "accept", "content" => %{"approved" => true}}
      })

    assert %{"id" => 2, "result" => %{"resultType" => "complete"}} =
             rpc(Server.new(opts), retry_msg)

    assert %{"error" => %{"code" => -32602}} = rpc(s, retry_msg, principal: "different")

    for bad <- [
          put_in(retry_msg, ["params", "arguments"], %{"extra" => 1}),
          put_in(retry_msg, ["params", "requestState"], token <> "a"),
          put_in(retry_msg, ["params", "inputResponses", "question", "content"], %{
            "approved" => "wrong"
          })
        ] do
      assert %{"error" => %{"code" => -32602}} = rpc(s, bad)
    end
  end

  test "prompt, completion and resource template handlers" do
    prompt = %{
      definition: %{"name" => "hello", "arguments" => [%{"name" => "name", "required" => true}]},
      handler: fn args, _ ->
        {:ok,
         %{
           "messages" => [
             %{"role" => "user", "content" => %{"type" => "text", "text" => args["name"]}}
           ]
         }}
      end
    }

    template = %{
      definition: %{"name" => "item", "uriTemplate" => "item:///{id}"},
      match: &String.starts_with?(&1, "item:///"),
      handler: fn p, _ -> {:ok, %{"contents" => [%{"uri" => p["uri"], "text" => "found"}]}} end
    }

    s =
      Server.new(
        prompts: [prompt],
        templates: [template],
        completion: fn _, _ -> {:ok, %{"completion" => %{"values" => ["Ada"]}}} end
      )

    assert %{"result" => %{"prompts" => [_]}} = rpc(s, request("prompts/list"))

    assert %{"result" => %{"messages" => [_]}} =
             rpc(
               s,
               request("prompts/get", %{"name" => "hello", "arguments" => %{"name" => "Ada"}})
             )

    assert %{"result" => %{"resourceTemplates" => [_]}} =
             rpc(s, request("resources/templates/list"))

    assert %{"result" => %{"contents" => [_], "cacheScope" => "private"}} =
             rpc(s, request("resources/read", %{"uri" => "item:///42"}))

    assert %{"result" => %{"completion" => %{"values" => ["Ada"]}}} =
             rpc(
               s,
               request("completion/complete", %{
                 "ref" => %{"type" => "ref/prompt", "name" => "hello"},
                 "argument" => %{"name" => "name", "value" => "A"}
               })
             )
  end

  test "an abandoned listener exits when the transport process goes down" do
    transport = spawn(fn -> Process.sleep(:infinity) end)
    observer = self()
    s = Server.new(subscriptions: true)

    listener =
      Task.async(fn ->
        Runtime.run(s, request("subscriptions/listen", %{"notifications" => %{}}),
          owner: transport,
          emit: fn _ ->
            send(observer, :ack)
            :ok
          end
        )
      end)

    assert_receive :ack, 1000
    Process.exit(transport, :kill)
    assert Task.await(listener) == :cancelled
  end

  test "subscription ACK precedes authorized notifications and graceful completion" do
    s =
      Server.new(
        subscriptions: true,
        tools: [tool("ok", fn _, _ -> {:ok, Server.text("ok")} end)]
      )

    msg =
      request("subscriptions/listen", %{
        "notifications" => %{"toolsListChanged" => true, "promptsListChanged" => true}
      })

    owner = self()
    ref = make_ref()

    listener =
      Task.async(fn ->
        Runtime.run(s, msg,
          cancel_ref: ref,
          emit: fn m ->
            send(owner, m)
            :ok
          end
        )
      end)

    assert_receive %{
                     "method" => "notifications/subscriptions/acknowledged",
                     "params" => %{"notifications" => filter}
                   },
                   1000

    assert filter == %{"toolsListChanged" => true}
    Runtime.publish(Wire.notify("notifications/prompts/list_changed", %{}))
    Runtime.publish(Wire.notify("notifications/tools/list_changed", %{}))

    assert_receive %{
                     "method" => "notifications/tools/list_changed",
                     "params" => %{"_meta" => %{"io.modelcontextprotocol/subscriptionId" => 1}}
                   },
                   1000

    send(listener.pid, {:close, ref})
    assert {:reply, %{"result" => %{"resultType" => "complete"}}} = Task.await(listener)
    refute_received %{"method" => "notifications/prompts/list_changed"}
  end
end
