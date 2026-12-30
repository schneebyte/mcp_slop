defmodule Mcp.Wire do
  @moduledoc "JSON-RPC envelopes and validation against the pinned MCP schema."
  @external_resource "schema/2026-07-28/schema.json"
  schema = hd(@external_resource) |> File.read!() |> JSON.decode!()

  @methods for {name, %{"properties" => %{"method" => %{"const" => method}}}} <- schema["$defs"],
               String.ends_with?(name, "Request"),
               method not in ["roots/list", "sampling/createMessage", "elicitation/create"],
               into: %{},
               do: {method, String.replace_suffix(name, "Request", "")}

  def methods, do: Map.keys(@methods)

  @external_resource "schema/tasks/schema.json"
  tasks = hd(@external_resource) |> File.read!() |> JSON.decode!()
  @external_resource "schema/skills/schema.json"
  skills = hd(@external_resource) |> File.read!() |> JSON.decode!()

  @task_methods %{
    "tasks/get" => "GetTask",
    "tasks/update" => "UpdateTask",
    "tasks/cancel" => "CancelTask"
  }
  @skill_methods %{
    "skills/list" => "ListSkills",
    "skills/get" => "GetSkill",
    "resources/directory/read" => "ReadResourceDirectory"
  }
  @registry @methods |> Map.merge(@task_methods) |> Map.merge(@skill_methods)

  def valid?(method, kind, value) do
    case @registry[method] do
      nil -> if kind == :result, do: is_map(value), else: valid?("RequestParams", value["params"])
      name -> valid?(name <> if(kind == :request, do: "Request", else: "Result"), value)
    end
  end

  for {document, methods, extra} <- [
        {schema, @methods,
         ~w(RequestParams Tool Prompt Resource ResourceTemplate ElicitRequest ElicitResult InputRequiredResult)},
        {tasks, @task_methods, ~w(CreateTaskResult)},
        {skills, @skill_methods, []}
      ],
      type <- extra ++ for({_, name} <- methods, suffix <- ~w(Request Result), do: name <> suffix) do
    validator = document |> Map.put("$ref", "#/$defs/" <> type) |> JSV.build!()

    def valid?(unquote(type), value),
      do: JSV.valid?(value, unquote(Macro.escape(validator)), cast: false)
  end

  def elicitation_response?(params, response) do
    valid?("ElicitResult", response) and
      if response["action"] == "accept" and params["mode"] != "url" do
        is_map(response["content"]) and
          JSV.valid?(response["content"], JSV.build!(params["requestedSchema"]), cast: false)
      else
        not Map.has_key?(response, "content")
      end
  rescue
    _ -> false
  end

  @spec classify(map()) :: :request | :notification | :response | :invalid
  def classify(%{"jsonrpc" => "2.0", "method" => m, "id" => id})
      when is_binary(m) and (is_integer(id) or is_binary(id)), do: :request

  def classify(%{"jsonrpc" => "2.0", "method" => m} = msg)
      when is_binary(m) and not is_map_key(msg, "id"), do: :notification

  def classify(%{"id" => _} = msg) when is_map_key(msg, "result") or is_map_key(msg, "error"),
    do: :response

  def classify(_), do: :invalid

  def decode(data) do
    case JSON.decode(data) do
      {:ok, message} when is_map(message) -> {:ok, message}
      {:ok, _} -> {:error, error(nil, -32600, "Invalid Request")}
      _ -> {:error, error(nil, -32700, "Parse error")}
    end
  end

  def error(id, code, message, data \\ nil) do
    detail = %{"code" => code, "message" => message}
    detail = if is_nil(data), do: detail, else: Map.put(detail, "data", data)
    envelope = %{"jsonrpc" => "2.0", "error" => detail}
    if is_nil(id), do: envelope, else: Map.put(envelope, "id", id)
  end

  def result(id, result), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}
  def notify(method, params), do: %{"jsonrpc" => "2.0", "method" => method, "params" => params}
end
