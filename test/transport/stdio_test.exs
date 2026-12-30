Code.require_file("support.ex", __DIR__)

defmodule Mcp.Transport.StdioFramingTest do
  use ExUnit.Case, async: true

  alias Mcp.Transport.Stdio

  test "encode_line emits one line with escaped newlines" do
    line = IO.iodata_to_binary(Stdio.encode_line(%{"text" => "a\nb", "u" => "世界"}))
    assert String.ends_with?(line, "\n")
    assert length(String.split(line, "\n")) == 2
    assert JSON.decode!(line) == %{"text" => "a\nb", "u" => "世界"}
  end

  test "classify" do
    assert Stdio.classify(%{"jsonrpc" => "2.0", "id" => 1, "method" => "x"}) == :request
    assert Stdio.classify(%{"jsonrpc" => "2.0", "id" => "a", "method" => "x"}) == :request
    assert Stdio.classify(%{"jsonrpc" => "2.0", "method" => "x"}) == :notification
    assert Stdio.classify(%{"jsonrpc" => "2.0", "id" => 1, "result" => %{}}) == :response
    assert Stdio.classify(%{"jsonrpc" => "2.0", "id" => 1, "error" => %{}}) == :response
    assert Stdio.classify(%{"jsonrpc" => "2.0", "id" => 1.5, "method" => "x"}) == :invalid
    assert Stdio.classify(%{"jsonrpc" => "2.0", "id" => nil, "method" => "x"}) == :invalid
    assert Stdio.classify(%{"foo" => 1}) == :invalid
  end
end

defmodule Mcp.Transport.StdioTest do
  use ExUnit.Case, async: false

  import Mcp.TransportTest.Support
  alias Mcp.TransportTest.Pipe
  alias Mcp.Transport.Stdio

  setup do
    Application.ensure_all_started(:mcp_server)
    input = Pipe.input()
    output = Pipe.output()

    opts = [
      input: input,
      output: output,
      logger_to_stderr: false,
      principal: "local-user",
      grants: ["g1"]
    ]

    server = server(self())
    task = Task.async(fn -> Stdio.run(server, opts) end)
    %{input: input, output: output, task: task}
  end

  defp next(output, timeout \\ 5_000) do
    receive do
      {:pipe_out, ^output, data} ->
        assert String.ends_with?(data, "\n")
        refute String.contains?(String.trim_trailing(data, "\n"), "\n")
        JSON.decode!(data)
    after
      timeout -> flunk("no output within #{timeout}ms")
    end
  end

  defp silent(output, timeout) do
    receive do
      {:pipe_out, ^output, data} -> flunk("unexpected output: #{data}")
    after
      timeout -> :ok
    end
  end

  test "request and response round trip with local trust context", %{input: input, output: output} do
    Pipe.push_json(input, call(1, "echo", %{"text" => "hi"}))
    assert %{"id" => 1} = reply = next(output)
    assert text(reply) == "hi"

    Pipe.push_json(input, call(2, "whoami", %{}))
    assert text(next(output)) == "local-user|g1"
  end

  test "direct call works without discovery and server/discover works", %{
    input: input,
    output: output
  } do
    Pipe.push_json(input, request("d", "server/discover"))
    assert %{"id" => "d", "result" => %{"supportedVersions" => ["2026-07-28"]}} = next(output)
  end

  test "parse errors and invalid requests are answered; blank lines and responses ignored", %{
    input: input,
    output: output
  } do
    Pipe.push(input, "{not json\n")
    assert %{"error" => %{"code" => -32700}} = msg = next(output)
    refute Map.has_key?(msg, "id")

    Pipe.push(input, "\n\r\n")
    Pipe.push_json(input, %{"jsonrpc" => "2.0", "id" => 9, "result" => %{}})
    Pipe.push_json(input, %{"jsonrpc" => "2.0", "id" => 1.5, "method" => "tools/list"})
    assert %{"error" => %{"code" => -32600}} = next(output)
    Pipe.push(input, "[1,2]\n")
    assert %{"error" => %{"code" => -32600}} = next(output)
    silent(output, 100)
  end

  test "CRLF line endings are accepted", %{input: input, output: output} do
    Pipe.push(input, [JSON.encode!(call(1, "echo", %{"text" => "crlf"})), "\r\n"])
    assert text(next(output)) == "crlf"
  end

  test "requests run concurrently and reply out of order", %{input: input, output: output} do
    Pipe.push_json(input, call(1, "slow", %{"ms" => 400}))
    assert_receive {:started, "slow", _}, 5_000
    Pipe.push_json(input, call(2, "echo", %{"text" => "fast"}))
    assert %{"id" => 2} = next(output)
    assert %{"id" => 1} = next(output)
  end

  test "duplicate in-flight id is rejected", %{input: input, output: output} do
    Pipe.push_json(input, call(1, "slow", %{"ms" => 300}))
    assert_receive {:started, "slow", _}, 5_000
    Pipe.push_json(input, call(1, "echo", %{"text" => "dup"}))
    assert %{"id" => 1, "error" => %{"code" => -32600}} = next(output)
    assert %{"id" => 1, "result" => _} = next(output)
  end

  test "cancellation stops work and suppresses the reply", %{input: input, output: output} do
    Pipe.push_json(input, call(1, "slow", %{"ms" => 10_000}))
    assert_receive {:started, "slow", worker}, 5_000
    mon = Process.monitor(worker)

    Pipe.push_json(input, %{
      "jsonrpc" => "2.0",
      "method" => "notifications/cancelled",
      "params" => %{"requestId" => 1, "reason" => "test"}
    })

    assert_receive {:DOWN, ^mon, :process, _, _}, 5_000

    Pipe.push_json(input, call(2, "echo", %{"text" => "after"}))
    assert %{"id" => 2} = next(output)
    silent(output, 200)
  end

  test "cancellation fences further progress notifications", %{input: input, output: output} do
    Pipe.push_json(input, call(1, "progress", %{"ms" => 300}, %{"progressToken" => "tok"}))

    assert %{"method" => "notifications/progress", "params" => %{"progressToken" => "tok"}} =
             next(output)

    assert_receive {:started, "progress", _}, 5_000

    Pipe.push_json(input, %{
      "jsonrpc" => "2.0",
      "method" => "notifications/cancelled",
      "params" => %{"requestId" => 1}
    })

    silent(output, 600)
  end

  test "cancelling an unknown or finished id is harmless", %{input: input, output: output} do
    Pipe.push_json(input, %{
      "jsonrpc" => "2.0",
      "method" => "notifications/cancelled",
      "params" => %{"requestId" => 99}
    })

    Pipe.push_json(input, call(1, "echo", %{"text" => "ok"}))
    assert text(next(output)) == "ok"
  end

  test "EOF drains in-flight work then returns", %{input: input, output: output, task: task} do
    Pipe.push_json(input, call(1, "slow", %{"ms" => 200}))
    assert_receive {:started, "slow", _}, 5_000
    Pipe.close(input)
    assert %{"id" => 1, "result" => _} = next(output)
    assert Task.await(task, 5_000) == :ok
  end

  test "EOF with nothing in flight returns immediately", %{input: input, task: task} do
    Pipe.close(input)
    assert Task.await(task, 1_000) == :ok
  end
end

defmodule Mcp.Transport.StdioDrainTimeoutTest do
  use ExUnit.Case, async: false

  import Mcp.TransportTest.Support
  alias Mcp.TransportTest.Pipe

  test "drain timeout kills stuck work after EOF" do
    Application.ensure_all_started(:mcp_server)
    input = Pipe.input()
    output = Pipe.output()
    me = self()

    task =
      Task.async(fn ->
        Mcp.Transport.Stdio.run(server(me),
          input: input,
          output: output,
          logger_to_stderr: false,
          drain_timeout: 100
        )
      end)

    Pipe.push_json(input, call(1, "slow", %{"ms" => 60_000}))
    assert_receive {:started, "slow", worker}, 5_000
    monitor = Process.monitor(worker)
    Pipe.close(input)
    assert Task.await(task, 2_000) == :ok
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 1000
  end
end

defmodule Mcp.Transport.StdioSubprocessTest do
  use ExUnit.Case, async: false

  import Mcp.TransportTest.Support

  @moduletag timeout: 120_000

  defp elixir_args(extra_script) do
    paths = Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin"))
    support = Path.expand("support.ex", __DIR__)

    script = """
    Code.require_file(#{inspect(support)})
    {:ok, _} = Application.ensure_all_started(:mcp_server)
    #{extra_script}
    """

    Enum.flat_map(paths, &["-pa", &1]) ++ ["-e", script]
  end

  defp collect(port, acc, want, timeout) do
    if length(acc) >= want do
      acc
    else
      receive do
        {^port, {:data, {:eol, line}}} -> collect(port, [JSON.decode!(line) | acc], want, timeout)
        {^port, {:exit_status, status}} -> [{:exit, status} | acc]
      after
        timeout -> acc
      end
    end
  end

  test "real subprocess: concurrent requests, cancellation, clean stdout" do
    elixir = System.find_executable("elixir")
    args = elixir_args("Mcp.Transport.Stdio.run(Mcp.TransportTest.Support.server())")

    port =
      Port.open({:spawn_executable, elixir}, [
        :binary,
        :exit_status,
        :use_stdio,
        :hide,
        {:line, 1_000_000},
        args: args
      ])

    send_msg = fn msg -> Port.command(port, [JSON.encode!(msg), "\n"]) end
    send_msg.(call(1, "slow", %{"ms" => 30_000}))
    send_msg.(call(2, "echo", %{"text" => "two"}))

    send_msg.(%{
      "jsonrpc" => "2.0",
      "method" => "notifications/cancelled",
      "params" => %{"requestId" => 1}
    })

    send_msg.(call(3, "echo", %{"text" => "three"}))

    # Every stdout line must be valid JSON (collect/4 decodes each line).
    replies = collect(port, [], 2, 60_000)
    assert Enum.sort(Enum.map(replies, & &1["id"])) == [2, 3]

    # The cancelled request never answers.
    assert collect(port, [], 1, 1_000) == []
    Port.close(port)
  end

  @tag :tmp_dir
  test "real subprocess: exits cleanly on stdin EOF after draining", %{tmp_dir: tmp_dir} do
    input = Path.join(tmp_dir, "input.jsonl")

    File.write!(input, [
      JSON.encode!(call(1, "slow", %{"ms" => 300})),
      "\n",
      JSON.encode!(request(2, "server/discover")),
      "\n"
    ])

    elixir = System.find_executable("elixir")

    shell_args =
      Enum.map_join(
        elixir_args("Mcp.Transport.Stdio.run(Mcp.TransportTest.Support.server())"),
        " ",
        &shell_quote/1
      )

    command = "#{shell_quote(elixir)} #{shell_args} < #{shell_quote(input)}"

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :use_stdio,
        :hide,
        {:line, 1_000_000},
        args: ["-c", command]
      ])

    results = collect(port, [], 3, 60_000)
    assert {:exit, 0} in results
    ids = for %{"id" => id} <- results, do: id
    assert Enum.sort(ids) == [1, 2]
  end

  defp shell_quote(s), do: "'" <> String.replace(s, "'", "'\\''") <> "'"
end
