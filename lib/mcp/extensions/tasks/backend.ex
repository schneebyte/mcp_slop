defmodule Mcp.Extensions.Tasks.Backend do
  @moduledoc """
  Supervised single-node job backend. Give each backend a dedicated private
  local `:dir` on a filesystem supporting atomic rename and directory sync,
  and a `:job` callback module or two-argument function. Use a stable `:name`
  for recovery. Keep the directory exclusive to this application.

  Options include `:ttl_ms` from creation (default one day, nil for unlimited),
  `:max_concurrency` (default 8), and `:publish` (defaults to Mcp.Runtime.publish/1).
  The optional `:clock` function returns Unix milliseconds.
  Publishing is best effort. Use a nonblocking publisher. All retained records
  fit in memory by design. Working revisions are replayed after restart.
  """
  use GenServer
  alias Mcp.Extensions.Tasks.{Lifecycle, Store}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  def call(server, request) do
    GenServer.call(server, request, :infinity)
  catch
    :exit, _ -> {:error, -32603, "Task backend unavailable"}
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    dir = Path.expand(Keyword.fetch!(opts, :dir))
    ttl = Keyword.get(opts, :ttl_ms, 86_400_000)
    max = Keyword.get(opts, :max_concurrency, 8)
    true = is_nil(ttl) or (is_integer(ttl) and ttl > 0)
    true = is_integer(max) and max > 0
    job = Keyword.fetch!(opts, :job)
    runner = if is_function(job, 2), do: job, else: &job.run/2

    state = %{
      dir: dir,
      clock: Keyword.get(opts, :clock, fn -> System.system_time(:millisecond) end),
      ttl: ttl,
      max: max,
      runner: runner,
      publish: Keyword.get(opts, :publish, &Mcp.Runtime.publish/1),
      tasks: Store.open(dir),
      workers: %{},
      queue: :queue.new()
    }

    state = sweep(state)
    {:ok, Enum.reduce(Map.values(state.tasks), state, &enqueue/2), {:continue, :dispatch}}
  end

  @impl true
  def handle_call({:create, job, owner, caps, schema}, _, state) do
    if Lifecycle.json?(job) do
      id = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      task = %{
        Lifecycle.new(id, job, owner, caps, state.clock.(), state.ttl)
        | output_schema: schema
      }

      state = commit(state, task)

      if Lifecycle.expired?(task, state.clock.()) do
        {:reply, {:error, -32603, "Task expired during creation"}, state, {:continue, :dispatch}}
      else
        {:reply, {:ok, Map.put(task.detail, "resultType", "task")}, state, {:continue, :dispatch}}
      end
    else
      {:reply, {:error, -32603, "Invalid task job"}, state}
    end
  end

  def handle_call({:filter, ids, owner}, _, state) do
    time = state.clock.()
    {:reply, Enum.filter(ids, &Lifecycle.authorized?(state.tasks[&1], owner, time)), state}
  end

  def handle_call({operation, id, owner, responses}, _, state) do
    task = state.tasks[id]
    time = state.clock.()

    cond do
      not Lifecycle.authorized?(task, owner, time) ->
        {:reply, {:error, -32602, "Task not found"}, state}

      operation == :get ->
        {:reply, {:ok, Map.put(task.detail, "resultType", "complete")}, state}

      operation == :update and not is_map(responses) ->
        {:reply, {:error, -32602, "Invalid inputResponses"}, state}

      true ->
        event = if operation == :update, do: {:update, responses}, else: :cancel

        case Lifecycle.step(task, event, time) do
          {:error, _, _} = error ->
            {:reply, error, state}

          next ->
            state = if next == task, do: state, else: commit(state, next)
            {:reply, {:ok, %{"resultType" => "complete"}}, state, {:continue, :dispatch}}
        end
    end
  end

  @impl true
  def handle_continue(:dispatch, state), do: {:noreply, dispatch(state)}

  @impl true
  def handle_info({ref, outcome}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    complete(ref, outcome, state)
  end

  def handle_info({:DOWN, ref, :process, _, _}, state), do: complete(ref, :crashed, state)
  def handle_info({:EXIT, _, _}, state), do: {:noreply, state}
  def handle_info(:sweep, state), do: {:noreply, sweep(state)}

  @impl true
  def terminate(_, state) do
    for {_, {_, _, pid}} <- state.workers, do: Process.exit(pid, :kill)
    :ok
  end

  defp complete(ref, outcome, state) do
    {{id, revision, _}, workers} = Map.pop!(state.workers, ref)
    state = %{state | workers: workers}
    task = state.tasks[id]
    time = state.clock.()

    state =
      if task && not Lifecycle.expired?(task, time) do
        case Lifecycle.step(task, {:outcome, revision, outcome}, time) do
          ^task -> state
          next -> commit(state, next)
        end
      else
        state
      end

    {:noreply, dispatch(state)}
  end

  defp commit(state, task) do
    id = task.detail["taskId"]
    Store.put(state.dir, task)
    state = put_in(state.tasks[id], task)
    if task.detail["status"] == "cancelled", do: stop_worker(state, id)
    if task.revision > 0, do: publish(state.publish, task)
    enqueue(task, state)
  end

  defp publish(publish, task) do
    publish.(Lifecycle.notification(task))
  catch
    _, _ -> :ok
  end

  defp enqueue(%{detail: %{"status" => "working", "taskId" => id}}, state),
    do: %{state | queue: :queue.in(id, state.queue)}

  defp enqueue(_, state), do: state

  defp dispatch(%{workers: workers, max: max} = state) when map_size(workers) >= max, do: state

  defp dispatch(state) do
    case :queue.out(state.queue) do
      {:empty, _} ->
        state

      {{:value, id}, queue} ->
        state = %{state | queue: queue}
        task = state.tasks[id]

        if task && task.detail["status"] == "working" &&
             not Lifecycle.expired?(task, state.clock.()) do
          runner = state.runner

          worker =
            Task.async(fn ->
              try do
                runner.(task.job, Lifecycle.context(task))
              catch
                _, _ -> :crashed
              end
            end)

          dispatch(put_in(state.workers[worker.ref], {id, task.revision, worker.pid}))
        else
          dispatch(state)
        end
    end
  end

  defp stop_worker(state, id) do
    for {_, {^id, _, pid}} <- state.workers, do: Process.exit(pid, :kill)
  end

  defp sweep(state) do
    time = state.clock.()

    tasks =
      Map.reject(state.tasks, fn {id, task} ->
        if Lifecycle.expired?(task, time) do
          stop_worker(state, id)
          Store.delete(state.dir, id)
          true
        else
          false
        end
      end)

    Process.send_after(self(), :sweep, min(state.ttl || 60_000, 60_000))
    %{state | tasks: tasks}
  end
end
