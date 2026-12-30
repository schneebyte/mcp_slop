defmodule Mcp.Extensions.TasksTest do
  use ExUnit.Case, async: true

  alias Mcp.Extensions.Tasks
  alias Mcp.Extensions.Tasks.{Backend, Lifecycle}

  @ctx %{
    principal: "alice",
    grants: ["read"],
    capabilities: %{
      "extensions" => %{"io.modelcontextprotocol/tasks" => %{}},
      "elicitation" => %{}
    }
  }
  @ack {:ok, %{"resultType" => "complete"}}
  @form %{
    "method" => "elicitation/create",
    "params" => %{
      "mode" => "form",
      "message" => "Continue?",
      "requestedSchema" => %{"type" => "object", "properties" => %{}}
    }
  }
  @accept %{"action" => "accept", "content" => %{}}
  @decline %{"action" => "decline"}
  @success {:ok, %{"content" => []}}

  defp backend(dir, opts \\ []) do
    parent = self()

    job = fn job, ctx ->
      send(parent, {:run, self(), job, ctx})

      receive do
        :crash -> raise "private job detail"
        outcome -> outcome
      end
    end

    start_supervised!(
      {Backend, Keyword.merge([dir: dir, job: job, publish: &send(parent, &1)], opts)}
    )
  end

  defp call(server, op, id, responses \\ nil, ctx \\ @ctx) do
    params = %{"taskId" => id, "inputResponses" => responses}
    Tasks.new(server).methods["tasks/" <> op].handler.(params, ctx)
  end

  test "catalog describes capability and HTTP routing for all three methods" do
    extension = Tasks.new(:jobs)
    assert extension.id == "io.modelcontextprotocol/tasks"
    assert extension.settings == %{}
    server = Mcp.Server.new(extensions: [extension])
    assert server.backend == :jobs
    assert Enum.sort(Map.keys(server.catalog.methods)) == ~w(tasks/cancel tasks/get tasks/update)

    for {_, entry} <- server.catalog.methods do
      assert entry.name_field == "taskId"
      assert entry.capability_required
    end
  end

  test "July URL requests need no legacy ID, and acceptance carries no form data" do
    task = Lifecycle.new("url", %{}, {"user", []}, %{"elicitation" => %{"url" => %{}}}, 0, nil)

    ask = %{
      "method" => "elicitation/create",
      "params" => %{
        "mode" => "url",
        "message" => "Confirm",
        "url" => "https://example.org/confirm"
      }
    }

    waiting = Lifecycle.step(task, {:outcome, 0, {:input_required, %{"url" => ask}, nil}}, 1)
    assert waiting.detail["status"] == "input_required"
    assert {:error, -32602, _} = Lifecycle.step(waiting, {:update, %{"url" => @accept}}, 2)

    assert Lifecycle.step(waiting, {:update, %{"url" => %{"action" => "accept"}}}, 2).detail[
             "status"
           ] == "working"
  end

  test "background tool results must satisfy the originating output schema" do
    task = %{
      Lifecycle.new("out", %{}, {"user", []}, %{}, 0, nil)
      | output_schema: %{"type" => "object", "required" => ["v"]}
    }

    assert Lifecycle.step(task, {:outcome, 0, @success}, 1).detail["status"] == "failed"
    result = {:ok, %{"content" => [], "structuredContent" => %{"v" => 42}}}
    assert Lifecycle.step(task, {:outcome, 0, result}, 1).detail["status"] == "completed"
  end

  test "pure replay fences stale outcomes across rounds and forbids key reuse" do
    task = Lifecycle.new("id", "job", {"alice", []}, @ctx.capabilities, 0, nil)
    ask = {:input_required, %{"first" => @form}, 1}
    waiting = Lifecycle.step(task, {:outcome, 0, ask}, 1)
    assert waiting.detail["status"] == "input_required"
    assert Lifecycle.step(task, {:outcome, 0, ask}, 1) == waiting
    resumed = Lifecycle.step(waiting, {:update, %{"first" => @accept}}, 2)
    assert resumed.revision == 2
    assert resumed == Lifecycle.step(resumed, {:outcome, 0, @success}, 3)
    failed = Lifecycle.step(resumed, {:outcome, 2, ask}, 3)
    assert failed.detail["status"] == "failed"
    assert failed.detail["error"]["code"] == -32603
    assert failed == Lifecycle.step(failed, :cancel, 4)
    cancelled = Lifecycle.step(waiting, :cancel, 2)
    refute Map.has_key?(cancelled.detail, "inputRequests")
    assert cancelled == Lifecycle.step(cancelled, {:outcome, 0, @success}, 3)
    refute Lifecycle.expired?(cancelled, 1_000_000)
  end

  test "unsupported elicitation and malformed tool outputs fail safely" do
    task = Lifecycle.new("id", nil, {"alice", []}, %{}, 0, 100)

    for outcome <- [
          {:input_required, %{"key" => @form}, nil},
          {:ok, %{"content" => [42]}},
          {:ok, %{"content" => [], "resultType" => "task"}}
        ] do
      assert %{"error" => %{"code" => -32603}} =
               Lifecycle.step(task, {:outcome, 0, outcome}, 1).detail
    end

    refute Lifecycle.expired?(task, 99)
    assert Lifecycle.expired?(task, 100)
  end

  @tag :tmp_dir
  test "immediate visibility, authorization, notifications and stable cancellation", %{
    tmp_dir: dir
  } do
    server = backend(dir)
    assert {:error, -32603, _} = Tasks.create(server, self(), @ctx)

    assert {:ok, %{"resultType" => "task", "taskId" => id, "status" => "working"}} =
             Tasks.create(server, %{"job" => 1}, @ctx)

    assert {:ok, %{"status" => "working", "resultType" => "complete"}} = call(server, "get", id)
    assert_receive {:run, pid, %{"job" => 1}, %{task_id: ^id, resume: nil}}, 1000
    monitor = Process.monitor(pid)
    assert [^id] = Tasks.filter(["unknown", id], Map.put(@ctx, :backend, server))

    for other <- [%{@ctx | principal: "eve"}, %{@ctx | grants: []}] do
      assert [] == Tasks.filter(server, [id], other)

      for op <- ~w(get cancel update) do
        assert {:error, -32602, _} = call(server, op, id, %{}, other)
        assert call(server, op, id, %{}, other) == call(server, op, "unknown", %{})
      end
    end

    assert @ack = call(server, "cancel", id)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 1000

    assert_receive %{
      "jsonrpc" => "2.0",
      "method" => "notifications/tasks",
      "params" => %{"status" => "cancelled"} = detail
    }

    assert @ack = call(server, "cancel", id)
    assert call(server, "get", id) == {:ok, Map.put(detail, "resultType", "complete")}
  end

  @tag :tmp_dir
  test "supervisor crash recovery replays working revision and preserves terminal result", %{
    tmp_dir: dir
  } do
    server = backend(dir, name: __MODULE__)
    assert {:ok, %{"taskId" => id}} = Tasks.create(server, "persist", @ctx)
    assert_receive {:run, _, "persist", context}, 1000
    Process.exit(server, :kill)
    assert_receive {:run, worker, "persist", ^context}, 2000
    send(worker, {:ok, %{"content" => [], "isError" => true}})

    assert_receive %{
                     "params" =>
                       %{
                         "taskId" => ^id,
                         "status" => "completed",
                         "result" => %{"isError" => true}
                       } = detail
                   },
                   1000

    stop_supervised!(Backend)
    server = backend(dir)
    assert @ack = call(server, "cancel", id)
    assert call(server, "get", id) == {:ok, Map.put(detail, "resultType", "complete")}
    refute_receive {:run, _, _, _}
  end

  @tag :tmp_dir
  test "partial responses survive restart and repeated keys cannot overwrite input", %{
    tmp_dir: dir
  } do
    server = backend(dir)
    {:ok, %{"taskId" => id}} = Tasks.create(server, "interactive", @ctx)
    assert_receive {:run, worker, _, _}, 1000
    send(worker, {:input_required, %{"a" => @form, "b" => @form}, "saved"})
    assert_receive %{"params" => %{"status" => "input_required"}}, 1000
    assert {:error, -32602, _} = call(server, "update", id)
    assert {:error, -32602, _} = call(server, "update", id, %{"a" => %{}})
    assert @ack = call(server, "update", id, %{"a" => @accept, "extra" => @decline})
    assert_receive %{"params" => %{"inputRequests" => pending}}
    assert pending == %{"b" => @form}
    stop_supervised!(Backend)
    server = backend(dir)
    assert {:ok, %{"inputRequests" => ^pending}} = call(server, "get", id)
    assert @ack = call(server, "update", id, %{"a" => @decline})
    assert @ack = call(server, "update", id, %{"b" => @decline})
    assert_receive %{"params" => %{"status" => "working"}}, 1000
    assert_receive {:run, next, "interactive", %{resume: resume}}, 1000
    assert resume == %{state: "saved", responses: %{"a" => @accept, "b" => @decline}}
    send(next, {:error, -32000, "Upstream failure"})

    assert_receive %{
                     "params" => %{
                       "status" => "failed",
                       "error" => %{"code" => -32000, "message" => "Upstream failure"}
                     }
                   },
                   1000
  end

  @tag :tmp_dir
  test "capacity is released after worker failure and private details are sanitized", %{
    tmp_dir: dir
  } do
    server = backend(dir, max_concurrency: 1)
    {:ok, %{"taskId" => id}} = Tasks.create(server, 1, @ctx)
    {:ok, _} = Tasks.create(server, 2, @ctx)
    assert_receive {:run, worker, 1, _}, 1000
    refute_receive {:run, _, 2, _}
    send(worker, :crash)

    assert_receive %{
                     "params" =>
                       %{"taskId" => ^id, "status" => "failed", "error" => %{"code" => -32603}} =
                         detail
                   },
                   1000

    refute inspect(detail) =~ "private job detail"
    assert_receive {:run, _, 2, _}, 1000
  end

  @tag :tmp_dir
  test "retention ends access and stops running work", %{tmp_dir: dir} do
    time = :atomics.new(1, [])
    server = backend(dir, ttl_ms: 60_000, clock: fn -> :atomics.get(time, 1) end)
    {:ok, %{"taskId" => id}} = Tasks.create(server, "expires", @ctx)
    assert_receive {:run, pid, _, _}, 1000
    monitor = Process.monitor(pid)
    :atomics.put(time, 1, 60_000)
    assert [] == Tasks.filter(server, [id], @ctx)
    send(server, :sweep)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 1500
    assert {:error, -32602, _} = call(server, "get", id)
    assert [] == Tasks.filter(server, [id], @ctx)
    assert File.ls!(dir) == []
  end

  @tag :tmp_dir
  test "a handle that expired during the durable write is never returned", %{tmp_dir: dir} do
    time = :atomics.new(1, [])
    server = backend(dir, ttl_ms: 60_000, clock: fn -> :atomics.add_get(time, 1, 60_000) end)

    assert {:error, -32603, "Task expired during creation"} =
             Tasks.create(server, "expires", @ctx)

    refute_receive {:run, _, _, _}
  end

  defmodule ExampleJob do
    @behaviour Mcp.Extensions.Tasks.Job
    @impl true
    def run(text, %{principal: "alice"}),
      do: {:ok, %{"content" => [%{"type" => "text", "text" => text}]}}
  end

  @tag :tmp_dir
  test "job module can return a complete tool result", %{tmp_dir: dir} do
    server = backend(dir, job: ExampleJob)
    assert {:ok, %{"taskId" => id}} = Tasks.create(server, "answer", @ctx)

    assert_receive %{
                     "params" => %{
                       "taskId" => ^id,
                       "status" => "completed",
                       "result" => %{
                         "resultType" => "complete",
                         "content" => [%{"text" => "answer"}]
                       }
                     }
                   },
                   2000
  end
end
