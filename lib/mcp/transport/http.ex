defmodule Mcp.Transport.HTTP do
  @moduledoc """
  Streamable HTTP binding (2026-07-28) as a Plug.

      plug Mcp.Transport.HTTP, server: MyApp.server()

  One POST per JSON-RPC message, no sessions, no GET stream. Everything is
  validated before execution, in this order: method, Origin, authorization,
  media types, body, JSON-RPC shape, metadata headers, per-operation scopes.

  A request runs in a worker calling `Mcp.Runtime.run/3`; the Plug process owns
  the exchange. A reply that arrives before any notification (and before
  `:sse_after`) is sent as `application/json` with the binding's status mapping.
  Otherwise the response becomes an SSE stream carrying request-scoped
  notifications and then the final response. Periodic comment keep-alives detect
  disconnects; a closed stream cancels the exchange and nothing more is written.
  Work is never indexed globally by JSON-RPC ID.

  Options:

    * `:server` (required) - an `%Mcp.Server{}`, or a zero-arity function returning one
    * `:allowed_origins` - `:loopback` (default), `:any`, or a list of origins
      such as `"https://app.example.com"`. Requests without `Origin` are allowed.
    * `:auth` - see `Mcp.Transport.HTTP.Auth`; when set, protected resource metadata
      is served on GET at the well-known paths and every POST needs a valid token
    * `:principal` / `:grants` - identity used when `:auth` is not set
      (default `"anonymous"` / `[]`)
    * `:timeout` - per-request deadline passed to the runtime
    * `:max_body` - bytes, default 4_000_000
    * `:sse_after` - ms before a pending request switches to SSE, default 1000
    * `:keepalive` - ms between SSE comment keep-alives, default 15_000
  """

  @behaviour Plug

  import Plug.Conn

  alias Mcp.Transport.HTTP.{Auth, Headers}

  @bad_request_codes [-32700, -32600, -32602, -32020, -32021, -32022]

  @impl true
  def init(opts) do
    server =
      Keyword.get(opts, :server) || raise ArgumentError, "Mcp.Transport.HTTP requires :server"

    if is_map(server), do: validate_server!(server)

    %{
      server: server,
      allowed_origins: Keyword.get(opts, :allowed_origins, :loopback),
      auth: Auth.new(Keyword.get(opts, :auth)),
      principal: Keyword.get(opts, :principal, "anonymous"),
      grants: Keyword.get(opts, :grants, []),
      run_opts: Keyword.take(opts, [:timeout]),
      max_body: Keyword.get(opts, :max_body, 4_000_000),
      sse_after: Keyword.get(opts, :sse_after, 1000),
      keepalive: Keyword.get(opts, :keepalive, 15_000)
    }
  end

  @impl true
  def call(%Plug.Conn{method: "GET"} = conn, %{auth: %{} = auth} = opts) do
    if conn.request_path in Auth.metadata_paths(auth) do
      conn
      |> put_resp_header("access-control-allow-origin", "*")
      |> send_json(200, Auth.metadata(auth))
      |> halt()
    else
      call_endpoint(conn, opts)
    end
  end

  def call(conn, opts), do: call_endpoint(conn, opts)

  defp call_endpoint(conn, opts) do
    with :ok <- check_method(conn),
         :ok <- check_origin(conn, opts.allowed_origins),
         {:ok, identity} <- authenticate(conn, opts),
         :ok <- check_query(conn),
         :ok <- check_content_type(conn),
         :ok <- check_accept(conn),
         {:ok, body, conn} <- read_full_body(conn, opts.max_body),
         {:ok, message} <- decode(body),
         {:ok, kind} <- classify(message),
         server = resolve(opts.server),
         :ok <- header_check(conn, message, server),
         :ok <- operation_scopes(opts.auth, identity, message) do
      run_opts = [principal: identity.principal, grants: identity.grants] ++ opts.run_opts
      execute(conn, kind, server, message, run_opts, opts) |> halt()
    else
      {:reject, status, extra_headers, body} -> reject(conn, status, extra_headers, body)
      {:reject, status, extra_headers, body, conn} -> reject(conn, status, extra_headers, body)
    end
  end

  defp reject(conn, status, extra_headers, nil),
    do: conn |> merge_resp_headers(extra_headers) |> send_resp(status, "") |> halt()

  defp reject(conn, status, extra_headers, body),
    do: conn |> merge_resp_headers(extra_headers) |> send_json(status, body) |> halt()

  # -- ingress checks --------------------------------------------------------

  defp check_method(%{method: "POST"}), do: :ok
  defp check_method(_), do: {:reject, 405, [{"allow", "POST"}], nil}

  defp check_origin(conn, policy) do
    case get_req_header(conn, "origin") do
      [] -> :ok
      [origin] -> if origin_allowed?(origin, policy), do: :ok, else: forbidden_origin()
      _ -> forbidden_origin()
    end
  end

  defp forbidden_origin, do: {:reject, 403, [], Mcp.Wire.error(nil, -32600, "Forbidden origin")}

  @doc "Origin policy check. Loopback policy accepts http(s) localhost, 127.0.0.0/8 and [::1]."
  @spec origin_allowed?(String.t(), :any | :loopback | [String.t()]) :: boolean()
  def origin_allowed?(_origin, :any), do: true

  def origin_allowed?(origin, :loopback) do
    case URI.parse(origin) do
      %URI{scheme: scheme, host: host, path: path}
      when scheme in ["http", "https"] and is_binary(host) and path in [nil, ""] ->
        host = String.downcase(host)

        host == "localhost" or host == "::1" or
          match?({:ok, {127, _, _, _}}, :inet.parse_ipv4strict_address(String.to_charlist(host)))

      _ ->
        false
    end
  end

  def origin_allowed?(origin, allowed) when is_list(allowed) do
    normalized = normalize_origin(origin)
    Enum.any?(allowed, &(normalize_origin(&1) == normalized))
  end

  defp normalize_origin(origin) do
    uri = URI.parse(origin)

    case uri do
      %URI{scheme: s, host: h} when is_binary(s) and is_binary(h) ->
        "#{String.downcase(s)}://#{String.downcase(h)}:#{uri.port}"

      _ ->
        {:invalid, origin}
    end
  end

  defp authenticate(_conn, %{auth: nil} = opts),
    do: {:ok, %{principal: opts.principal, grants: opts.grants, scopes: []}}

  defp authenticate(conn, %{auth: auth}) do
    case Auth.authenticate(auth, conn.req_headers) do
      {:ok, identity} -> {:ok, identity}
      {:error, status, challenge} -> {:reject, status, [{"www-authenticate", challenge}], nil}
    end
  end

  defp check_query(conn) do
    if String.contains?(conn.query_string, "access_token="),
      do:
        {:reject, 400, [],
         Mcp.Wire.error(nil, -32600, "Access tokens must not be sent in the query string")},
      else: :ok
  end

  defp check_content_type(conn) do
    case get_req_header(conn, "content-type") do
      [value] ->
        if media_type(value) == "application/json",
          do: :ok,
          else:
            {:reject, 415, [],
             Mcp.Wire.error(nil, -32600, "Content-Type must be application/json")}

      _ ->
        {:reject, 415, [], Mcp.Wire.error(nil, -32600, "Content-Type must be application/json")}
    end
  end

  defp check_accept(conn) do
    types =
      conn
      |> get_req_header("accept")
      |> Enum.flat_map(&String.split(&1, ","))
      |> Enum.map(&media_type/1)

    ok? =
      fn wanted ->
        [major, _] = String.split(wanted, "/")
        Enum.any?(types, &(&1 in [wanted, "*/*", major <> "/*"]))
      end

    if ok?.("application/json") and ok?.("text/event-stream"),
      do: :ok,
      else:
        {:reject, 406, [],
         Mcp.Wire.error(nil, -32600, "Accept must include application/json and text/event-stream")}
  end

  defp media_type(value),
    do: value |> String.split(";") |> hd() |> String.trim() |> String.downcase()

  defp read_full_body(conn, max) do
    case read_body(conn, length: max, read_length: min(max, 1_000_000)) do
      {:ok, body, conn} ->
        {:ok, body, conn}

      {:more, _, conn} ->
        {:reject, 413, [], Mcp.Wire.error(nil, -32600, "Request body too large"), conn}

      {:error, _} ->
        {:reject, 400, [], Mcp.Wire.error(nil, -32700, "Parse error")}
    end
  end

  defp decode(body) do
    case Mcp.Wire.decode(body) do
      {:ok, message} -> {:ok, message}
      {:error, error} -> {:reject, 400, [], error}
    end
  end

  defp classify(message) do
    case Mcp.Wire.classify(message) do
      kind when kind in [:request, :notification] ->
        {:ok, kind}

      _ ->
        id = if is_binary(message["id"]) or is_integer(message["id"]), do: message["id"]
        {:reject, 400, [], Mcp.Wire.error(id, -32600, "Invalid Request")}
    end
  end

  # Header requirements for notification POSTs are not defined by this revision.
  defp header_check(conn, %{"id" => id} = message, server) do
    case Headers.validate(conn.req_headers, message, catalog(server)) do
      :ok -> :ok
      {:error, code, msg} -> {:reject, 400, [], Mcp.Wire.error(id, code, msg)}
    end
  end

  defp header_check(_conn, _message, _server), do: :ok

  defp operation_scopes(auth, identity, message) do
    params = if is_map(message["params"]), do: message["params"], else: %{}

    case Auth.authorize_operation(auth, identity, message["method"], params) do
      :ok -> :ok
      {:error, status, challenge} -> {:reject, status, [{"www-authenticate", challenge}], nil}
    end
  end

  defp validate_server!(server) do
    for {name, entry} <- server.catalog.tools do
      case Headers.validate_annotations(entry.definition["inputSchema"]) do
        :ok -> :ok
        {:error, reason} -> raise ArgumentError, "Invalid header for #{name}: #{reason}"
      end
    end

    server
  end

  defp resolve(server) when is_function(server, 0), do: validate_server!(server.())
  defp resolve(server), do: server

  defp catalog(server) when is_map(server), do: Map.get(server, :catalog)
  defp catalog(_), do: nil

  # -- execution ---------------------------------------------------------------

  defp execute(conn, :notification, server, message, run_opts, _opts) do
    case safe_run(server, message, run_opts) do
      {:reply, %{"error" => _} = error} -> send_json(conn, status_for(error), error)
      _ -> send_resp(conn, 202, "")
    end
  end

  defp execute(conn, :request, server, message, run_opts, opts) do
    owner = self()
    ref = make_ref()

    run_opts =
      run_opts ++
        [
          owner: owner,
          cancel_ref: ref,
          emit: fn notification ->
            send(owner, {:mcp_emit, ref, notification})
            :ok
          end
        ]

    {pid, mon} =
      spawn_monitor(fn ->
        send(owner, {:mcp_done, ref, safe_run(server, message, run_opts)})
      end)

    exchange = %{ref: ref, pid: pid, mon: mon, id: message["id"], keepalive: opts.keepalive}
    timer = Process.send_after(self(), {:mcp_sse_after, ref}, opts.sse_after)

    receive do
      {:mcp_done, ^ref, outcome} ->
        Process.cancel_timer(timer)
        finish(exchange)
        reply_json(conn, exchange, outcome)

      {:mcp_emit, ^ref, notification} ->
        Process.cancel_timer(timer)
        conn |> start_sse() |> sse_send(exchange, notification)

      {:mcp_sse_after, ^ref} ->
        conn |> start_sse() |> stream(exchange)

      {:DOWN, ^mon, :process, _, _reason} ->
        Process.cancel_timer(timer)
        flush(ref)
        send_json(conn, 500, Mcp.Wire.error(exchange.id, -32603, "Internal error"))
    end
  end

  defp reply_json(conn, _exchange, {:reply, message}),
    do: send_json(conn, status_for(message), message)

  defp reply_json(conn, _exchange, _no_reply_or_cancelled), do: send_resp(conn, 202, "")

  defp start_sse(conn) do
    conn
    |> put_resp_header("content-type", "text/event-stream")
    |> put_resp_header("cache-control", "no-cache")
    |> put_resp_header("x-accel-buffering", "no")
    |> send_chunked(200)
  end

  defp sse_send(conn, exchange, message) do
    case write_chunk(conn, ["event: message\ndata: ", JSON.encode!(message), "\n\n"]) do
      {:ok, conn} -> stream(conn, exchange)
      {:closed, conn} -> abandon(conn, exchange)
    end
  end

  defp stream(conn, %{ref: ref, mon: mon} = exchange) do
    receive do
      {:mcp_emit, ^ref, notification} ->
        sse_send(conn, exchange, notification)

      {:mcp_done, ^ref, outcome} ->
        finish(exchange)

        case outcome do
          {:reply, message} ->
            case write_chunk(conn, ["event: message\ndata: ", JSON.encode!(message), "\n\n"]) do
              {_, conn} -> conn
            end

          _ ->
            conn
        end

      {:DOWN, ^mon, :process, _, _reason} ->
        flush(ref)

        {_, conn} =
          write_chunk(conn, [
            "event: message\ndata: ",
            JSON.encode!(Mcp.Wire.error(exchange.id, -32603, "Internal error")),
            "\n\n"
          ])

        conn
    after
      exchange.keepalive ->
        case write_chunk(conn, ":\n\n") do
          {:ok, conn} -> stream(conn, exchange)
          {:closed, conn} -> abandon(conn, exchange)
        end
    end
  end

  defp write_chunk(conn, data) do
    case chunk(conn, data) do
      {:ok, conn} -> {:ok, conn}
      {:error, _} -> {:closed, conn}
    end
  rescue
    _ -> {:closed, conn}
  end

  # The client closed the stream: cancel the exchange and write nothing more.
  defp abandon(conn, %{pid: pid, ref: ref} = exchange) do
    send(pid, {:cancel, ref})
    finish(exchange)
    conn
  end

  defp finish(%{mon: mon, ref: ref}) do
    Process.demonitor(mon, [:flush])
    flush(ref)
  end

  # Plug processes may be reused for keep-alive connections; drop stale messages.
  defp flush(ref) do
    receive do
      {:mcp_emit, ^ref, _} -> flush(ref)
      {:mcp_sse_after, ^ref} -> flush(ref)
    after
      0 -> :ok
    end
  end

  defp safe_run(server, message, run_opts) do
    Mcp.Runtime.run(server, message, run_opts)
  rescue
    exception ->
      require Logger
      Logger.error("MCP request crashed: " <> Exception.format(:error, exception, __STACKTRACE__))
      {:reply, Mcp.Wire.error(message["id"], -32603, "Internal error")}
  end

  @doc "HTTP status for a JSON reply under this binding."
  @spec status_for(map()) :: pos_integer()
  def status_for(%{"error" => %{"code" => code}}) when code in @bad_request_codes, do: 400
  def status_for(%{"error" => %{"code" => -32601}}), do: 404
  def status_for(%{"error" => %{"code" => -32603}}), do: 500
  def status_for(_), do: 200

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(body))
  end
end
