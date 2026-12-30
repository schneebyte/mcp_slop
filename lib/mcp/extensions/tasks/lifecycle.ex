defmodule Mcp.Extensions.Tasks.Lifecycle do
  @moduledoc """
  Pure task transitions. Times are Unix milliseconds. Only the detail map
  is public. Stale worker outcomes and redundant commands are no-ops.
  """
  defstruct [
    :detail,
    :expires,
    :job,
    :owner,
    :output_schema,
    :capabilities,
    :resume,
    revision: 0,
    used: MapSet.new()
  ]

  def new(id, job, owner, capabilities, now, ttl) do
    stamp = timestamp(now)

    %__MODULE__{
      owner: owner,
      job: job,
      capabilities: capabilities,
      expires: ttl && now + ttl,
      detail: %{
        "taskId" => id,
        "status" => "working",
        "ttlMs" => ttl,
        "createdAt" => stamp,
        "lastUpdatedAt" => stamp
      }
    }
  end

  def expired?(task, now), do: task.expires != nil and now >= task.expires

  def authorized?(%{owner: {principal, required}} = task, {principal, grants}, now),
    do: not expired?(task, now) and Enum.all?(required, &(&1 in grants))

  def authorized?(_, _, _), do: false

  def context(task) do
    {principal, grants} = task.owner

    %{
      principal: principal,
      grants: grants,
      task_id: task.detail["taskId"],
      capabilities: task.capabilities,
      revision: task.revision,
      resume: task.resume
    }
  end

  def notification(task),
    do: %{"jsonrpc" => "2.0", "method" => "notifications/tasks", "params" => task.detail}

  def step(%{detail: %{"status" => status}} = task, :cancel, now)
      when status in ["working", "input_required"], do: finish(task, "cancelled", %{}, now)

  def step(
        %{revision: rev, detail: %{"status" => "working"}} = task,
        {:outcome, rev, value},
        now
      ),
      do: outcome(task, value, now)

  def step(%{detail: %{"inputRequests" => requests}} = task, {:update, responses}, now)
      when is_map(responses) do
    accepted = Map.take(responses, Map.keys(requests))

    cond do
      map_size(accepted) == 0 ->
        task

      not Enum.all?(accepted, fn {key, value} ->
        Mcp.Wire.elicitation_response?(requests[key]["params"], value)
      end) ->
        {:error, -32602, "Invalid inputResponses"}

      true ->
        pending = Map.drop(requests, Map.keys(accepted))
        task = update_in(task.resume.responses, &Map.merge(&1, accepted))

        if pending == %{} do
          change(task, "working", %{}, now)
        else
          change(task, "input_required", %{"inputRequests" => pending}, now)
        end
    end
  end

  def step(task, _, _), do: task

  defp outcome(task, {:ok, %{"content" => content} = result}, now) when is_list(content) do
    if json?(result) and valid_output?(task.output_schema, result) and
         Mcp.Wire.valid?("CallToolResult", Map.put_new(result, "resultType", "complete")) and
         Map.get(result, "resultType", "complete") == "complete" do
      finish(task, "completed", %{"result" => Map.put(result, "resultType", "complete")}, now)
    else
      invalid(task, now)
    end
  end

  defp outcome(task, {:error, code, message}, now) when is_integer(code) and is_binary(message) do
    if String.valid?(message) do
      finish(
        task,
        "failed",
        %{"error" => %{"code" => code, "message" => message}, "statusMessage" => message},
        now
      )
    else
      invalid(task, now)
    end
  end

  defp outcome(task, {:input_required, requests, state}, now)
       when is_map(requests) and map_size(requests) > 0 do
    keys = MapSet.new(Map.keys(requests))

    if json?(requests) and json?(state) and MapSet.disjoint?(task.used, keys) and
         Enum.all?(requests, fn {_, req} ->
           Mcp.Wire.valid?("ElicitRequest", req) and
             supported?(req, task.capabilities["elicitation"])
         end) do
      task = %{
        task
        | used: MapSet.union(task.used, keys),
          resume: %{state: state, responses: %{}}
      }

      change(task, "input_required", %{"inputRequests" => requests}, now)
    else
      invalid(task, now)
    end
  end

  defp outcome(task, _, now), do: invalid(task, now)

  # Persist the original schema as data so recovery validates the original contract.
  defp valid_output?(nil, _), do: true
  defp valid_output?(_, %{"isError" => true}), do: true

  defp valid_output?(schema, result) do
    JSV.valid?(result["structuredContent"], JSV.build!(schema), cast: false)
  rescue
    _ -> false
  end

  defp invalid(task, now), do: outcome(task, {:error, -32603, "Task execution failed"}, now)

  defp supported?(
         %{"method" => "elicitation/create", "params" => %{"message" => msg} = params},
         caps
       )
       when is_map(caps) and is_binary(msg) do
    case Map.get(params, "mode", "form") do
      "form" ->
        (caps == %{} or is_map(caps["form"])) and
          match?(%{"type" => "object"}, params["requestedSchema"])

      "url" ->
        is_map(caps["url"]) and is_binary(params["url"])

      _ ->
        false
    end
  end

  defp supported?(_, _), do: false

  defp finish(task, status, payload, now) do
    change(
      %{task | resume: nil, job: nil, used: MapSet.new(), capabilities: %{}},
      status,
      payload,
      now
    )
  end

  defp change(task, status, payload, now) do
    detail =
      task.detail
      |> Map.delete("inputRequests")
      |> Map.merge(payload)
      |> Map.put("status", status)
      |> Map.put("lastUpdatedAt", timestamp(now))

    %{task | detail: detail, revision: task.revision + 1}
  end

  defp timestamp(now), do: DateTime.from_unix!(now, :millisecond) |> DateTime.to_iso8601()

  def json?(value) do
    JSON.decode!(JSON.encode!(value)) === value
  rescue
    _ -> false
  end
end
