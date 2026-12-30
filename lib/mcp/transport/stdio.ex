defmodule Mcp.Transport.Stdio do
  @moduledoc """
  Newline-delimited JSON-RPC over standard streams (or any IO device pair).

  One loop process owns the channel: a reader process forwards lines, each
  request runs in its own worker calling `Mcp.Runtime.run/3`, and every write
  goes through the loop, so stdout has a single serialized writer.

  `notifications/cancelled` is routed by in-flight request ID within this
  channel. Cancellation fences the ID immediately: queued notifications and a
  racing reply for it are dropped. On EOF the loop drains in-flight work (up to
  `:drain_timeout`) and returns.

  Options:

    * `:input` / `:output` - IO devices, default `:stdio`
    * `:principal` - trusted local identity, default `"local"`
    * `:grants` - trusted local grants, default `[]`
    * `:timeout` - per-request deadline passed to the runtime
    * `:max_concurrency` - running workers, default 64; further requests queue
    * `:max_queue` - queued requests before rejecting with -32603, default 1024
    * `:drain_timeout` - ms to wait for in-flight work after EOF, default 5000
    * `:logger_to_stderr` - move the default logger handler off stdout when
      output is `:stdio`, default true
  """

  require Logger

  @cancelled "notifications/cancelled"

  @spec run(term(), keyword()) :: :ok
  def run(server, opts \\ []) do
    input = Keyword.get(opts, :input, :stdio)
    output = Keyword.get(opts, :output, :stdio)

    if output == :stdio and Keyword.get(opts, :logger_to_stderr, true), do: logger_to_stderr()
    if input == :stdio, do: :io.setopts(:standard_io, binary: true, encoding: :latin1)

    loop = self()
    {reader, reader_ref} = spawn_monitor(fn -> read_loop(input, loop) end)

    state = %{
      server: server,
      output: output,
      reader: reader,
      reader_ref: reader_ref,
      run_opts:
        [
          principal: Keyword.get(opts, :principal, "local"),
          grants: Keyword.get(opts, :grants, [])
        ] ++
          Keyword.take(opts, [:timeout]),
      max: Keyword.get(opts, :max_concurrency, 64),
      max_queue: Keyword.get(opts, :max_queue, 1024),
      drain_timeout: Keyword.get(opts, :drain_timeout, 5000),
      # id => %{pid, mon, ref}
      inflight: %{},
      # mon => id
      monitors: %{},
      queue: :queue.new(),
      eof: false
    }

    loop(state)
  end

  # -- framing (pure) --------------------------------------------------------

  @doc false
  @spec encode_line(map()) :: iodata()
  def encode_line(message), do: [JSON.encode!(message), ?\n]

  defdelegate classify(message), to: Mcp.Wire

  # -- reader ----------------------------------------------------------------

  defp read_loop(input, loop) do
    case IO.binread(input, :line) do
      data when is_binary(data) ->
        send(loop, {:stdio_line, self(), data})

        receive do
          {:read_next, ^loop} -> read_loop(input, loop)
        end

      _eof_or_error ->
        send(loop, {:stdio_eof, self()})
    end
  end

  # -- loop ------------------------------------------------------------------

  defp loop(%{eof: true, inflight: inflight, queue: queue} = state)
       when map_size(inflight) == 0 do
    if :queue.is_empty(queue), do: :ok, else: loop(start_queued(state))
  end

  defp loop(state) do
    receive do
      {:stdio_line, reader, data} when reader == state.reader ->
        next = handle_line(state, data)
        send(reader, {:read_next, self()})
        loop(next)

      {:stdio_eof, reader} when reader == state.reader ->
        loop(drain(state))

      {:DOWN, ref, :process, _, _} when ref == state.reader_ref ->
        loop(drain(state))

      {:stdio_emit, id, ref, notification} ->
        if active?(state, id, ref), do: write(state, notification)
        loop(state)

      {:stdio_done, id, ref, outcome} ->
        if active?(state, id, ref) do
          with {:reply, message} <- outcome, do: write(state, message)
          loop(%{state | inflight: Map.delete(state.inflight, id)})
        else
          loop(state)
        end

      {:DOWN, mon, :process, _, reason} ->
        state |> worker_down(mon, reason) |> start_queued() |> loop()

      {:drain_timeout, ref} when ref == state.reader_ref ->
        Enum.each(state.inflight, fn {_, %{pid: pid}} -> Process.exit(pid, :kill) end)
        :ok
    end
  end

  defp drain(%{eof: true} = state), do: state

  defp drain(state) do
    if state.drain_timeout != :infinity do
      Process.send_after(self(), {:drain_timeout, state.reader_ref}, state.drain_timeout)
    end

    for {_, %{listener: true, pid: pid, ref: ref}} <- state.inflight, do: send(pid, {:close, ref})
    %{state | eof: true}
  end

  defp active?(state, id, ref), do: match?(%{ref: ^ref}, Map.get(state.inflight, id))

  defp handle_line(state, data) do
    line = data |> String.trim_trailing("\n") |> String.trim_trailing("\r")

    if String.trim(line) == "" do
      state
    else
      case Mcp.Wire.decode(line) do
        {:ok, message} -> dispatch(state, classify(message), message)
        {:error, error} -> write(state, error)
      end
    end
  end

  defp dispatch(state, :notification, %{"jsonrpc" => "2.0", "method" => @cancelled} = message) do
    params = if is_map(message["params"]), do: message["params"], else: %{}
    cancel(state, params["requestId"])
  end

  defp dispatch(state, :notification, _), do: state

  defp dispatch(state, :request, %{"id" => id} = message) do
    queued? = :queue.any(fn {qid, _} -> qid == id end, state.queue)

    cond do
      Map.has_key?(state.inflight, id) or queued? ->
        write(state, Mcp.Wire.error(id, -32600, "Request ID already in flight"))
        state

      map_size(state.inflight) < state.max ->
        start_worker(state, message)

      :queue.len(state.queue) < state.max_queue ->
        %{state | queue: :queue.in({id, message}, state.queue)}

      true ->
        write(state, Mcp.Wire.error(id, -32603, "Server overloaded"))
        state
    end
  end

  # Clients must not send responses; ignore them.
  defp dispatch(state, :response, _message), do: state

  defp dispatch(state, :invalid, message) do
    id = if is_binary(message["id"]) or is_integer(message["id"]), do: message["id"]
    write(state, Mcp.Wire.error(id, -32600, "Invalid Request"))
    state
  end

  defp cancel(state, id) do
    case Map.pop(state.inflight, id) do
      {%{pid: pid, ref: ref}, inflight} ->
        # Fence first: removing the ID drops any queued emit or reply for it.
        send(pid, {:cancel, ref})
        %{state | inflight: inflight}

      {nil, _} ->
        %{state | queue: :queue.filter(fn {qid, _} -> qid != id end, state.queue)}
    end
  end

  defp start_worker(state, %{"id" => id} = message) do
    loop = self()
    ref = make_ref()
    server = state.server
    listener = message["method"] == "subscriptions/listen"
    stdio = state.output == :stdio

    run_opts =
      state.run_opts ++
        [
          owner: loop,
          cancel_ref: ref,
          emit: fn notification ->
            send(loop, {:stdio_emit, id, ref, notification})
            :ok
          end
        ]

    {pid, mon} =
      spawn_monitor(fn ->
        if stdio,
          do: Process.group_leader(self(), Process.whereis(:standard_error))

        outcome = safe_run(server, message, run_opts)
        send(loop, {:stdio_done, id, ref, outcome})
      end)

    if listener and state.eof, do: send(pid, {:close, ref})

    %{
      state
      | inflight:
          Map.put(state.inflight, id, %{pid: pid, mon: mon, ref: ref, listener: listener}),
        monitors: Map.put(state.monitors, mon, {id, ref})
    }
  end

  defp safe_run(server, message, run_opts) do
    Mcp.Runtime.run(server, message, run_opts)
  rescue
    exception ->
      Logger.error("MCP request crashed: " <> Exception.format(:error, exception, __STACKTRACE__))
      {:reply, Mcp.Wire.error(message["id"], -32603, "Internal error")}
  end

  defp worker_down(state, mon, reason) do
    case Map.pop(state.monitors, mon) do
      {nil, _} ->
        state

      {{id, ref}, monitors} ->
        state = %{state | monitors: monitors}

        # The done message is always sent before a normal exit, so it has been handled.
        if reason != :normal and active?(state, id, ref),
          do: write(state, Mcp.Wire.error(id, -32603, "Internal error"))

        if active?(state, id, ref),
          do: %{state | inflight: Map.delete(state.inflight, id)},
          else: state
    end
  end

  defp start_queued(state) do
    if map_size(state.inflight) < state.max do
      case :queue.out(state.queue) do
        {{:value, {_id, message}}, rest} ->
          start_queued(start_worker(%{state | queue: rest}, message))

        {:empty, _} ->
          state
      end
    else
      state
    end
  end

  defp write(state, message) do
    IO.binwrite(state.output, encode_line(message))
    state
  end

  defp logger_to_stderr do
    case :logger.get_handler_config(:default) do
      {:ok, %{config: %{type: :standard_io}} = handler} ->
        config = Map.put(handler.config, :type, :standard_error)

        with {:error, _} <- :logger.update_handler_config(:default, :config, config) do
          :logger.remove_handler(:default)

          :logger.add_handler(
            :default,
            handler.module,
            %{handler | config: config} |> Map.drop([:id, :module])
          )
        end

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end
end
