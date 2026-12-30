defmodule Mcp.TransportTest.Support do
  @moduledoc false

  @version "2026-07-28"

  def meta(extra \\ %{}) do
    Map.merge(
      %{
        "io.modelcontextprotocol/protocolVersion" => @version,
        "io.modelcontextprotocol/clientCapabilities" => %{}
      },
      extra
    )
  end

  def request(id, method, params \\ %{}, meta_extra \\ %{}) do
    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => method,
      "params" => Map.put(params, "_meta", meta(meta_extra))
    }
  end

  def call(id, tool, args, meta_extra \\ %{}),
    do: request(id, "tools/call", %{"name" => tool, "arguments" => args}, meta_extra)

  def text(%{"result" => %{"content" => [%{"text" => t} | _]}}), do: t

  @doc """
  Test server. `observer` receives `{:started, tool, pid}` from slow handlers.
  """
  def server(observer \\ nil) do
    tools = [
      %{
        definition: %{
          "name" => "echo",
          "description" => "Echo text",
          "inputSchema" => %{
            "type" => "object",
            "properties" => %{
              "text" => %{"type" => "string"},
              "region" => %{"type" => "string", "x-mcp-header" => "Region"},
              "count" => %{"type" => "integer", "x-mcp-header" => "Count"}
            },
            "required" => ["text"]
          }
        },
        handler: fn args, _ctx ->
          {:ok, %{"content" => [%{"type" => "text", "text" => args["text"]}]}}
        end
      },
      %{
        definition: %{
          "name" => "whoami",
          "description" => "Return principal and grants",
          "inputSchema" => %{"type" => "object"}
        },
        handler: fn _args, ctx ->
          {:ok,
           %{
             "content" => [
               %{"type" => "text", "text" => "#{ctx.principal}|#{Enum.join(ctx.grants, ",")}"}
             ]
           }}
        end
      },
      %{
        definition: %{
          "name" => "slow",
          "description" => "Sleeps until cancelled",
          "inputSchema" => %{
            "type" => "object",
            "properties" => %{"ms" => %{"type" => "integer"}}
          }
        },
        handler: fn args, _ctx ->
          if observer, do: send(observer, {:started, "slow", self()})
          Process.sleep(args["ms"] || 10_000)
          {:ok, %{"content" => [%{"type" => "text", "text" => "slept"}]}}
        end
      },
      %{
        definition: %{
          "name" => "progress",
          "description" => "Reports progress then waits",
          "inputSchema" => %{
            "type" => "object",
            "properties" => %{"ms" => %{"type" => "integer"}}
          }
        },
        handler: fn args, ctx ->
          ctx.progress.(1, "half")
          if observer, do: send(observer, {:started, "progress", self()})
          Process.sleep(args["ms"] || 0)
          ctx.progress.(2, "done")
          {:ok, %{"content" => [%{"type" => "text", "text" => "finished"}]}}
        end
      }
    ]

    Mcp.Server.new(info: %{"name" => "transport-test", "version" => "0.0.1"}, tools: tools)
  end
end

defmodule Mcp.TransportTest.Pipe do
  @moduledoc false
  # Minimal Erlang I/O device: an input end fed by `push/2` and closed by `close/1`,
  # or an output end forwarding writes to an owner as {:pipe_out, pid, binary}.

  def input, do: spawn_link(fn -> input_loop(:queue.new(), nil, false) end)
  def output(owner \\ self()), do: spawn_link(fn -> output_loop(owner) end)

  def push(pipe, data), do: send(pipe, {:push, IO.iodata_to_binary(data)})
  def push_json(pipe, message), do: push(pipe, [JSON.encode!(message), "\n"])
  def close(pipe), do: send(pipe, :close)

  defp input_loop(lines, waiting, closed) do
    receive do
      {:push, data} ->
        lines = Enum.reduce(String.split(data, ~r/(?<=\n)/, trim: true), lines, &:queue.in/2)
        serve(lines, waiting, closed)

      :close ->
        serve(lines, waiting, true)

      {:io_request, from, ref, {:get_line, _enc, _prompt}} ->
        serve(lines, {from, ref}, closed)

      {:io_request, from, ref, {:get_line, _prompt}} ->
        serve(lines, {from, ref}, closed)

      {:io_request, from, ref, _other} ->
        send(from, {:io_reply, ref, :ok})
        input_loop(lines, waiting, closed)
    end
  end

  defp serve(lines, nil, closed), do: input_loop(lines, nil, closed)

  defp serve(lines, {from, ref}, closed) do
    case :queue.out(lines) do
      {{:value, line}, rest} ->
        send(from, {:io_reply, ref, line})
        input_loop(rest, nil, closed)

      {:empty, _} when closed ->
        send(from, {:io_reply, ref, :eof})
        input_loop(lines, nil, closed)

      {:empty, _} ->
        input_loop(lines, {from, ref}, closed)
    end
  end

  defp output_loop(owner) do
    receive do
      {:io_request, from, ref, {:put_chars, _enc, data}} ->
        send(owner, {:pipe_out, self(), IO.iodata_to_binary(data)})
        send(from, {:io_reply, ref, :ok})

      {:io_request, from, ref, {:put_chars, _enc, m, f, a}} ->
        send(owner, {:pipe_out, self(), IO.iodata_to_binary(apply(m, f, a))})
        send(from, {:io_reply, ref, :ok})

      {:io_request, from, ref, _other} ->
        send(from, {:io_reply, ref, {:error, :request}})
    end

    output_loop(owner)
  end
end

defmodule Mcp.TransportTest.Client do
  @moduledoc false
  # Raw HTTP/1.1 client over :gen_tcp so tests control headers and disconnects.

  @base_headers [
    {"content-type", "application/json"},
    {"accept", "application/json, text/event-stream"}
  ]

  def mcp_headers(%{"method" => method} = message) do
    params = message["params"] || %{}

    name =
      case method do
        "tools/call" -> params["name"]
        "prompts/get" -> params["name"]
        "resources/read" -> params["uri"]
        _ -> nil
      end

    [{"mcp-protocol-version", "2026-07-28"}, {"mcp-method", method}] ++
      if(name, do: [{"mcp-name", Mcp.Transport.HTTP.Headers.encode_value(name)}], else: [])
  end

  def post(port, message, opts \\ []) do
    body = if is_binary(message), do: message, else: JSON.encode!(message)

    headers =
      Keyword.get_lazy(opts, :headers, fn ->
        @base_headers ++ if(is_map(message), do: mcp_headers(message), else: [])
      end) ++ Keyword.get(opts, :extra, [])

    request(
      port,
      Keyword.get(opts, :method, "POST"),
      Keyword.get(opts, :path, "/mcp"),
      headers,
      body
    )
  end

  def request(port, method, path, headers, body \\ "") do
    {:ok, socket} = open(port, method, path, headers, body)
    response = read_all(socket, "")
    :gen_tcp.close(socket)
    parse(response)
  end

  def open(port, method, path, headers, body) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :raw])

    head =
      [
        "#{method} #{path} HTTP/1.1\r\n",
        "host: 127.0.0.1:#{port}\r\n",
        "connection: close\r\n",
        "content-length: #{byte_size(body)}\r\n",
        Enum.map(headers, fn {k, v} -> "#{k}: #{v}\r\n" end),
        "\r\n"
      ]

    :ok = :gen_tcp.send(socket, [head, body])
    {:ok, socket}
  end

  defp read_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, data} -> read_all(socket, acc <> data)
      {:error, :closed} -> acc
    end
  end

  @doc "Reads from an open socket until `pattern` appears in the accumulated data."
  def read_until(socket, acc, pattern, timeout \\ 5_000) do
    if String.contains?(acc, pattern) do
      {:ok, acc}
    else
      case :gen_tcp.recv(socket, 0, timeout) do
        {:ok, data} -> read_until(socket, acc <> data, pattern, timeout)
        error -> {error, acc}
      end
    end
  end

  def parse(raw) do
    [head, body] = String.split(raw, "\r\n\r\n", parts: 2)
    [status_line | header_lines] = String.split(head, "\r\n")
    [_, status | _] = String.split(status_line, " ")

    headers =
      for line <- header_lines do
        [k, v] = String.split(line, ":", parts: 2)
        {String.downcase(k), String.trim(v)}
      end

    body =
      if List.keyfind(headers, "transfer-encoding", 0) == {"transfer-encoding", "chunked"},
        do: dechunk(body, ""),
        else: body

    %{status: String.to_integer(status), headers: headers, body: body}
  end

  def header(%{headers: headers}, name) do
    case List.keyfind(headers, name, 0) do
      {_, v} -> v
      nil -> nil
    end
  end

  def json(%{body: body}), do: JSON.decode!(body)

  def sse_events(body) do
    body
    |> String.split("\n\n", trim: true)
    |> Enum.flat_map(fn event ->
      for "data: " <> data <- String.split(event, "\n"), do: JSON.decode!(data)
    end)
  end

  def dechunk(data, acc) do
    case String.split(data, "\r\n", parts: 2) do
      [size_hex, rest] ->
        case Integer.parse(size_hex, 16) do
          {0, _} ->
            acc

          {size, _} when byte_size(rest) >= size ->
            dechunk(
              binary_part(rest, size + 2, byte_size(rest) - size - 2),
              acc <> binary_part(rest, 0, size)
            )

          _ ->
            acc
        end

      _ ->
        acc
    end
  end
end
