defmodule Mcp.Core do
  @moduledoc """
  Pure per-request transition system. Start with a decoded JSON object, then
  feed operation outcomes back with the reference from the matching command.
  A terminal exchange ignores every subsequent event.
  """
  alias Mcp.Core.{Catalog, Router, Subscription}
  alias Mcp.Wire
  @version "2026-07-28"
  @multi ~w(tools/call resources/read prompts/get)
  @cache ~w(server/discover tools/list prompts/list resources/list resources/templates/list resources/read)

  defstruct [
    :id,
    :method,
    :params,
    :ctx,
    :token,
    :progress,
    :pending,
    :filter,
    ref: 0,
    phase: :new
  ]

  @type t :: %__MODULE__{}
  @type command ::
          {:reply | :notify, map()}
          | {:stop_work, pos_integer()}
          | {:invoke | :open | :seal | :task | :subscribe, pos_integer(), term()}
  @type event ::
          :cancel
          | :close
          | :timeout
          | {:event, map()}
          | {:progress, pos_integer(), number(), String.t() | nil}
          | {:outcome, pos_integer(), term()}
  @type transition :: {t(), [command()]}
  def version, do: @version

  @spec start(Catalog.t(), map(), map()) :: transition()
  def start(c, ctx, %{"jsonrpc" => "2.0", "method" => m, "id" => id} = msg)
      when is_binary(m) and (is_integer(id) or is_binary(id)) do
    x = %__MODULE__{id: id, method: m, params: msg["params"]}

    cond do
      Map.has_key?(msg, "result") or Map.has_key?(msg, "error") ->
        fail(x, -32600, "Invalid request")

      !Wire.valid?("RequestParams", x.params) ->
        fail(x, -32602, "Invalid request metadata")

      true ->
        meta = x.params["_meta"]
        v = meta["io.modelcontextprotocol/protocolVersion"]
        caps = meta["io.modelcontextprotocol/clientCapabilities"]

        ctx =
          Map.merge(%{principal: "local", grants: []}, ctx)
          |> Map.merge(%{capabilities: caps, resume: nil})

        x = %{x | ctx: ctx, token: meta["progressToken"]}

        cond do
          v != @version ->
            fail(x, -32022, "Unsupported protocol version", %{
              "supported" => [@version],
              "requested" => v
            })

          !Wire.valid?(m, :request, msg) ->
            fail(x, -32602, "Invalid params")

          true ->
            decide(c, x, Router.route(c, x))
        end
    end
  end

  def start(_, _, %{"jsonrpc" => "2.0", "method" => m} = msg)
      when is_binary(m) and not is_map_key(msg, "id"),
      do: {%__MODULE__{phase: :done}, []}

  def start(_, _, _), do: fail(%__MODULE__{}, -32600, "Invalid request")

  @spec step(Catalog.t(), t(), event()) :: transition()
  def step(_, %{phase: :done} = x, _), do: {x, []}
  def step(_, x, :cancel), do: {%{x | phase: :done}, [{:stop_work, x.ref}]}
  def step(_, x, :timeout), do: fail(x, -32603, "Request timed out")

  def step(_, %{phase: :invoke, token: t, ref: ref} = x, {:progress, ref, n, msg})
      when not is_nil(t) and is_number(n) and (is_nil(x.progress) or n > x.progress) and
             (is_binary(msg) or is_nil(msg)) do
    params = %{"progressToken" => t, "progress" => n}
    params = if msg, do: Map.put(params, "message", msg), else: params
    {%{x | progress: n}, [{:notify, Wire.notify("notifications/progress", params)}]}
  end

  def step(c, %{phase: phase, ref: ref} = x, {:outcome, ref, outcome})
      when phase in [:invoke, :open, :seal, :task, :subscribe] do
    case {phase, outcome} do
      {_, {:error, code, msg}} when is_integer(code) and is_binary(msg) ->
        fail(x, code, msg)

      {:invoke, result} ->
        decide(c, x, result)

      {:open, {:ok, resume}} ->
        {key, args} = x.pending
        issue(%{x | ctx: %{x.ctx | resume: resume}}, :invoke, {key, args})

      {:seal, {:ok, state}} ->
        finish(c, x, %{"inputRequests" => x.pending, "requestState" => state}, "input_required")

      {:task, {:ok, result}} ->
        finish(c, x, result, "task")

      {:subscribe, {:ok, filter}} ->
        ack =
          Wire.notify(
            "notifications/subscriptions/acknowledged",
            Subscription.tag(%{"notifications" => filter}, x.id)
          )

        {%{x | phase: :listening, filter: filter}, [{:notify, ack}]}

      _ ->
        internal(x)
    end
  end

  def step(_, %{phase: :listening} = x, {:event, event}) do
    if Subscription.matches?(x.filter, event) do
      params = Subscription.tag(Map.get(event, "params", %{}), x.id)
      {x, [{:notify, Wire.notify(event["method"], params)}]}
    else
      {x, []}
    end
  end

  def step(c, %{phase: :listening} = x, :close),
    do: finish(c, x, Subscription.tag(%{}, x.id), "complete")

  def step(_, x, _), do: {x, []}

  defp decide(c, x, {:ok, result}) when is_map(result), do: finish(c, x, result, "complete")

  defp decide(_, x, {:error, code, message}) when is_integer(code) and is_binary(message),
    do: fail(x, code, message)

  defp decide(_, x, {:missing, caps}),
    do: fail(x, -32021, "Missing required client capability", %{"requiredCapabilities" => caps})

  defp decide(_, %{phase: :new} = x, {:invoke, key, args}) do
    cond do
      x.method in @multi and is_binary(x.params["requestState"]) ->
        issue(
          %{x | pending: {key, args}},
          :open,
          {x.params["requestState"], Map.get(x.params, "inputResponses", %{})}
        )

      x.method in @multi and Map.has_key?(x.params, "inputResponses") ->
        fail(x, -32602, "Missing request state")

      true ->
        issue(x, :invoke, {key, args})
    end
  end

  defp decide(_, %{phase: :new} = x, {:listen, filter, ids}),
    do: issue(x, :subscribe, {filter, ids})

  defp decide(c, %{method: "tools/call"} = x, {:task, job}) do
    cond do
      is_nil(c.task_extension) ->
        internal(x)

      !is_map(get_in(x.ctx.capabilities, ["extensions", c.task_extension])) ->
        decide(c, x, {:missing, %{"extensions" => %{c.task_extension => %{}}}})

      true ->
        issue(x, :task, job)
    end
  end

  defp decide(c, %{method: m} = x, {:input_required, requests, state})
       when m in @multi and is_map(requests) and map_size(requests) > 0 do
    caps = x.ctx.capabilities["elicitation"]

    if Enum.all?(requests, fn {k, v} -> is_binary(k) and Wire.valid?("ElicitRequest", v) end) do
      modes = for {_, r} <- requests, into: %{}, do: {Map.get(r["params"], "mode", "form"), %{}}
      offered = if caps == %{}, do: %{"form" => %{}}, else: caps || %{}
      missing = Map.drop(modes, Map.keys(offered))

      if missing == %{},
        do: issue(%{x | pending: requests}, :seal, {requests, state}),
        else: decide(c, x, {:missing, %{"elicitation" => missing}})
    else
      internal(x)
    end
  end

  defp decide(_, x, _), do: internal(x)

  defp issue(x, phase, payload) do
    ref = x.ref + 1
    {%{x | phase: phase, ref: ref}, [{phase, ref, payload}]}
  end

  defp finish(_, x, %{"_meta" => m}, _) when not is_map(m), do: internal(x)

  defp finish(c, x, result, type) do
    meta = Map.put(Map.get(result, "_meta", %{}), "io.modelcontextprotocol/serverInfo", c.info)
    result = Map.merge(result, %{"_meta" => meta, "resultType" => type})

    result =
      if type == "complete" and
           (x.method in @cache or get_in(c.methods, [x.method, :cache]) == true),
         do: Map.merge(%{"ttlMs" => 0, "cacheScope" => "private"}, result),
         else: result

    valid =
      case type do
        "task" -> Wire.valid?("CreateTaskResult", result)
        "input_required" -> Wire.valid?("InputRequiredResult", result)
        "complete" -> Wire.valid?(x.method, :result, result) and output_valid?(c, x, result)
      end

    if valid, do: reply(x, Wire.result(x.id, result)), else: internal(x)
  end

  defp output_valid?(c, %{method: "tools/call", params: p}, r) do
    schema = c.tools[p["name"]].output

    is_nil(schema) or r["isError"] == true or
      JSV.valid?(r["structuredContent"], schema, cast: false)
  end

  defp output_valid?(_, _, _), do: true
  defp internal(x), do: fail(x, -32603, "Internal error")
  defp fail(x, code, msg, data \\ nil), do: reply(x, Wire.error(x.id, code, msg, data))
  defp reply(x, msg), do: {%{x | phase: :done}, [{:reply, msg}]}
end
