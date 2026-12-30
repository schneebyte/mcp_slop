defmodule Mcp.Runtime do
  @moduledoc """
  Synchronous interpreter for one exchange. A transport owns the calling
  process. Send {:cancel, cancel_ref} to stop it, or {:close, cancel_ref}
  to complete an active subscription gracefully.
  """
  alias Mcp.{Core, Wire}
  alias Mcp.Runtime.Continuation

  def run(server, message, opts \\ []) do
    ctx = %{
      principal: Keyword.get(opts, :principal, "local"),
      grants: Keyword.get(opts, :grants, [])
    }

    owner_ref = if owner = opts[:owner], do: Process.monitor(owner)

    env = %{
      owner_ref: owner_ref,
      server: server,
      ref: Keyword.get_lazy(opts, :cancel_ref, &make_ref/0),
      timeout: Keyword.get(opts, :timeout, 30_000),
      emit: Keyword.get(opts, :emit, fn _ -> :ok end)
    }

    try do
      drive(env, Core.start(server.catalog, ctx, message))
    after
      if owner_ref, do: Process.demonitor(owner_ref, [:flush])
    end
  rescue
    _ -> {:reply, Wire.error(message["id"], -32603, "Internal error")}
  end

  @doc "Deliver a notification to local listeners. Use separate topics for isolated deployments."
  def publish(event, topic \\ :default) do
    Registry.dispatch(Mcp.Listeners, topic, fn listeners ->
      for {pid, ref} <- listeners do
        case Process.info(pid, :message_queue_len) do
          {:message_queue_len, n} when n < 256 -> send(pid, {:event, ref, event})
          _ -> send(pid, {:cancel, ref})
        end
      end
    end)
  end

  defp drive(_, {_, [{:reply, msg}]}) do
    JSON.encode!(msg)
    {:reply, msg}
  end

  defp drive(_, {_, [{:stop_work, _}]}), do: :cancelled
  defp drive(_, {_, []}), do: :no_reply

  defp drive(env, {x, [{:invoke, ref, {key, args}}]}) do
    owner = self()

    progress = fn n, msg ->
      if x.token != nil, do: send(owner, {:progress, env.ref, ref, n, msg})
      :ok
    end

    ctx = Map.put(x.ctx, :progress, progress)
    handler = Map.fetch!(env.server.handlers, key)

    worker =
      Task.Supervisor.async_nolink(Mcp.Workers, fn ->
        try do
          handler.(args, ctx)
        catch
          _, _ -> {:error, -32603, "Handler failed"}
        end
      end)

    watch_owner(owner, worker.pid)

    timer =
      if env.timeout != :infinity,
        do: Process.send_after(self(), {:deadline, env.ref, ref}, env.timeout)

    event =
      try do
        await(env, x, worker.ref)
      after
        if timer, do: Process.cancel_timer(timer)
        Task.shutdown(worker, :brutal_kill)
      end

    resume(env, x, event)
  end

  defp drive(env, {x, [{:subscribe, ref, {filter, ids}}]}) do
    allowed =
      if ids == [] or !env.server.backend,
        do: [],
        else: env.server.task_adapter.filter(env.server.backend, ids, x.ctx)

    filter = if allowed == [], do: filter, else: Map.put(filter, "taskIds", allowed)
    topic = env.server.topic
    {:ok, _} = Registry.register(Mcp.Listeners, topic, env.ref)

    try do
      listen(env, Core.step(env.server.catalog, x, {:outcome, ref, {:ok, filter}}))
    after
      Registry.unregister(Mcp.Listeners, topic)
    end
  end

  defp drive(env, {x, [{op, ref, value}]}) do
    result =
      case op do
        :seal ->
          Continuation.seal(env.server.secret, x, value)

        :open ->
          Continuation.open(env.server.secret, x, value)

        :task ->
          schema = env.server.catalog.tools[x.params["name"]].definition["outputSchema"]

          env.server.task_adapter.create(
            env.server.backend,
            value,
            Map.put(x.ctx, :output_schema, schema)
          )
      end

    resume(env, x, {:outcome, ref, result})
  end

  # Unlinked workers isolate handler crashes. Also stop them if a transport
  # forcibly terminates the exchange before its cleanup block can run.
  defp watch_owner(owner, worker) do
    spawn(fn ->
      exchange = Process.monitor(owner)
      work = Process.monitor(worker)

      receive do
        {:DOWN, ^exchange, _, _, _} -> Process.exit(worker, :kill)
        {:DOWN, ^work, _, _, _} -> :ok
      end
    end)
  end

  defp resume(env, x, event), do: drive(env, Core.step(env.server.catalog, x, event))

  defp await(%{ref: id} = env, %{ref: ref} = x, monitor) do
    receive do
      {^monitor, result} ->
        Process.demonitor(monitor, [:flush])
        {:outcome, ref, result}

      {:DOWN, ^monitor, :process, _, _} ->
        {:outcome, ref, {:error, -32603, "Worker stopped"}}

      {:DOWN, ref, :process, _, _} when ref == env.owner_ref ->
        :cancel

      {:cancel, ^id} ->
        :cancel

      {:deadline, ^id, ^ref} ->
        :timeout

      {:progress, ^id, ^ref, n, msg} ->
        {next, commands} = Core.step(env.server.catalog, x, {:progress, ref, n, msg})
        if emit(env, commands) == :ok, do: await(env, next, monitor), else: :cancel
    end
  end

  defp listen(%{ref: id} = env, {x, commands}) do
    if emit(env, commands) == :ok do
      receive do
        {:DOWN, ref, :process, _, _} when ref == env.owner_ref ->
          resume(env, x, :cancel)

        {:cancel, ^id} ->
          resume(env, x, :cancel)

        {:close, ^id} ->
          resume(env, x, :close)

        {:event, ^id, event} ->
          if permitted?(env.server, event, x.ctx) do
            listen(env, Core.step(env.server.catalog, x, {:event, event}))
          else
            listen(env, {x, []})
          end
      end
    else
      resume(env, x, :cancel)
    end
  end

  defp permitted?(
         server,
         %{"method" => "notifications/tasks", "params" => %{"taskId" => id}},
         ctx
       ),
       do: server.backend != nil and server.task_adapter.filter(server.backend, [id], ctx) == [id]

  defp permitted?(_, _, _), do: true
  defp emit(_, []), do: :ok
  defp emit(env, [{:notify, msg}]), do: env.emit.(msg)
end
