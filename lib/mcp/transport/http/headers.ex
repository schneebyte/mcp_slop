defmodule Mcp.Transport.HTTP.Headers do
  @moduledoc """
  Pure Streamable HTTP binding rules for request metadata headers.

  Validates `MCP-Protocol-Version`, `Mcp-Method`, `Mcp-Name` and annotated
  `Mcp-Param-*` mirrors against a decoded JSON-RPC body before anything executes.
  Header rules are derived from catalog data (tool `inputSchema` `x-mcp-header`
  annotations and extension method `:name_field` settings). No I/O.
  """

  @header_mismatch -32020
  @max_safe 9_007_199_254_740_991

  @name_fields %{
    "tools/call" => "name",
    "prompts/get" => "name",
    "resources/read" => "uri"
  }

  @typedoc "Lowercased header name => value (first occurrence)."
  @type headers :: %{optional(String.t()) => String.t()}

  @doc """
  Validates request metadata headers against the decoded body.

  `headers` is a list of `{lowercase_name, value}` pairs as provided by Plug.
  `catalog` may be `nil` or a map/struct with `:tools` (name => entry with
  `:definition`) and `:methods` (method => entry with optional `:name_field`).

  Returns `:ok` or `{:error, -32020, message}`.
  """
  @spec validate([{String.t(), String.t()}], map(), map() | nil) ::
          :ok | {:error, integer(), String.t()}
  def validate(header_list, %{"method" => method} = body, catalog) do
    headers = collect(header_list)
    params = if is_map(body["params"]), do: body["params"], else: %{}

    with :ok <- check_version(headers, params),
         :ok <- check_method(headers, method),
         :ok <- check_name(headers, method, params, catalog) do
      check_params(headers, method, params, catalog)
    end
  end

  def validate(_headers, _body, _catalog), do: :ok

  @doc "Groups headers by lowercased name, keeping the list of all values."
  @spec collect([{String.t(), String.t()}]) :: %{String.t() => [String.t()]}
  def collect(header_list) do
    Enum.reduce(Enum.reverse(header_list), %{}, fn {k, v}, acc ->
      Map.update(acc, String.downcase(k), [v], &[v | &1])
    end)
  end

  defp single(headers, name) do
    case Map.get(headers, name) do
      nil -> :missing
      [v] -> {:ok, v}
      [_ | _] -> :duplicate
    end
  end

  defp mismatch(msg), do: {:error, @header_mismatch, "Header mismatch: " <> msg}

  defp check_version(headers, params) do
    body_version = get_in_map(params, ["_meta", "io.modelcontextprotocol/protocolVersion"])

    case single(headers, "mcp-protocol-version") do
      :missing ->
        mismatch("required MCP-Protocol-Version header is missing")

      :duplicate ->
        mismatch("MCP-Protocol-Version header repeated")

      {:ok, value} ->
        cond do
          not plain_safe?(value) ->
            mismatch("MCP-Protocol-Version header contains invalid characters")

          # A missing body version is reported by the runtime as invalid params.
          is_nil(body_version) ->
            :ok

          value == body_version ->
            :ok

          true ->
            mismatch("MCP-Protocol-Version header does not match body protocol version")
        end
    end
  end

  defp check_method(headers, method) do
    case single(headers, "mcp-method") do
      :missing -> mismatch("required Mcp-Method header is missing")
      :duplicate -> mismatch("Mcp-Method header repeated")
      {:ok, ^method} -> :ok
      {:ok, _} -> mismatch("Mcp-Method header does not match body method")
    end
  end

  @doc "Returns the body field mirrored into `Mcp-Name` for `method`, or nil."
  @spec name_field(String.t(), map() | nil) :: String.t() | nil
  def name_field(method, catalog) do
    case Map.fetch(@name_fields, method) do
      {:ok, field} ->
        field

      :error ->
        case catalog_methods(catalog) do
          %{^method => entry} when is_map(entry) -> Map.get(entry, :name_field)
          _ -> nil
        end
    end
  end

  defp check_name(headers, method, params, catalog) do
    case name_field(method, catalog) do
      nil ->
        :ok

      field ->
        body_value = Map.get(params, field)

        case single(headers, "mcp-name") do
          :missing ->
            mismatch("required Mcp-Name header is missing")

          :duplicate ->
            mismatch("Mcp-Name header repeated")

          {:ok, raw} ->
            case decode_value(raw) do
              {:ok, decoded} when is_binary(body_value) and decoded == body_value -> :ok
              {:ok, _} -> mismatch("Mcp-Name header does not match body #{field}")
              :error -> mismatch("Mcp-Name header is malformed")
            end
        end
    end
  end

  defp check_params(headers, "tools/call", params, catalog) do
    with name when is_binary(name) <- params["name"],
         %{} = entry <- Map.get(catalog_tools(catalog), name),
         %{} = definition <- Map.get(entry, :definition),
         %{} = schema <- definition["inputSchema"] do
      args = if is_map(params["arguments"]), do: params["arguments"], else: %{}
      # Unrecognized Mcp-Param-* headers are ignored, as intermediaries forward them.
      Enum.reduce_while(header_annotations(schema), :ok, fn {header, path}, :ok ->
        key = "mcp-param-" <> String.downcase(header)

        case check_param(headers, key, header, get_in_map(args, path)) do
          :ok -> {:cont, :ok}
          err -> {:halt, err}
        end
      end)
    else
      _ -> :ok
    end
  end

  defp check_params(_headers, _method, _params, _catalog), do: :ok

  defp check_param(headers, key, header, value) do
    case {single(headers, key), value} do
      {:missing, nil} ->
        :ok

      {:missing, _} ->
        mismatch("required Mcp-Param-#{header} header is missing")

      {:duplicate, _} ->
        mismatch("Mcp-Param-#{header} header repeated")

      {{:ok, raw}, nil} ->
        case decode_value(raw) do
          :error -> mismatch("Mcp-Param-#{header} header contains invalid characters")
          {:ok, _} -> mismatch("Mcp-Param-#{header} header present but argument is absent")
        end

      {{:ok, raw}, value} ->
        case decode_value(raw) do
          :error ->
            mismatch("Mcp-Param-#{header} header contains invalid characters")

          {:ok, decoded} ->
            if param_matches?(decoded, value),
              do: :ok,
              else: mismatch("Mcp-Param-#{header} header does not match argument")
        end
    end
  end

  defp param_matches?(decoded, value) when is_binary(value), do: decoded == value
  defp param_matches?(decoded, true), do: decoded == "true"
  defp param_matches?(decoded, false), do: decoded == "false"

  defp param_matches?(decoded, value) when is_integer(value) or is_float(value) do
    case Float.parse(String.trim(decoded)) do
      {number, ""} -> number == value
      _ -> false
    end
  rescue
    _ -> false
  end

  defp param_matches?(_decoded, _value), do: false

  @doc """
  Collects `x-mcp-header` annotations statically reachable through `properties`
  chains. Returns `[{header_name, path}]`.
  """
  @spec header_annotations(map()) :: [{String.t(), [String.t()]}]
  def header_annotations(schema), do: walk(schema, []) |> Enum.reverse()

  defp walk(%{"properties" => props}, path) when is_map(props) do
    props
    |> Enum.sort_by(fn {k, _} -> k end)
    |> Enum.reduce([], fn
      {key, %{} = sub}, acc ->
        here =
          case sub["x-mcp-header"] do
            h when is_binary(h) -> [{h, path ++ [key]}]
            _ -> []
          end

        walk(sub, path ++ [key]) ++ here ++ acc

      _, acc ->
        acc
    end)
  end

  defp walk(_schema, _path), do: []

  # Only an unbroken path through properties can be mirrored into one header.
  # Do not treat example data or property names as schema keywords.
  defp reachable?(schema, position) when is_map(schema) do
    Enum.all?(schema, fn
      {"x-mcp-header", value} ->
        position == :property and is_binary(value)

      {"properties", fields} when is_map(fields) ->
        child = if position == :blocked, do: :blocked, else: :property
        Enum.all?(fields, fn {_, field} -> reachable?(field, child) end)

      {key, fields}
      when key in ~w($defs definitions patternProperties dependentSchemas) and is_map(fields) ->
        Enum.all?(fields, fn {_, field} -> reachable?(field, :blocked) end)

      {key, items} when key in ~w(oneOf anyOf allOf prefixItems) and is_list(items) ->
        Enum.all?(items, &reachable?(&1, :blocked))

      {key, field}
      when key in ~w(items if then else not contains propertyNames additionalProperties unevaluatedProperties unevaluatedItems contentSchema) ->
        reachable?(field, :blocked)

      _ ->
        true
    end)
  end

  defp reachable?(_, _), do: true

  @doc """
  Validates an `x-mcp-header` annotation set for a tool input schema.
  Returns `:ok` or `{:error, reason}`.
  """
  @spec validate_annotations(map()) :: :ok | {:error, String.t()}
  def validate_annotations(schema) do
    annotations = header_annotations(schema)
    names = Enum.map(annotations, fn {h, _} -> String.downcase(h) end)

    cond do
      not reachable?(schema, :root) ->
        {:error, "x-mcp-header must be a string on a statically reachable property"}

      Enum.any?(annotations, fn {h, _} -> not token?(h) end) ->
        {:error, "x-mcp-header value is not an HTTP token"}

      length(Enum.uniq(names)) != length(names) ->
        {:error, "x-mcp-header values are not case-insensitively unique"}

      true ->
        Enum.find_value(annotations, :ok, fn {h, path} ->
          sub = get_in_map(schema, Enum.flat_map(path, &["properties", &1]))

          if sub["type"] in ["string", "integer", "boolean"],
            do: nil,
            else: {:error, "x-mcp-header #{h} applied to non-primitive type"}
        end)
    end
  end

  @doc """
  Decodes a header value, honouring the `=?base64?...?=` sentinel.
  Returns `{:ok, value}` or `:error` for invalid characters or bad Base64.
  """
  @spec decode_value(String.t()) :: {:ok, String.t()} | :error
  def decode_value(raw) when is_binary(raw) do
    cond do
      not field_value?(raw) ->
        :error

      String.starts_with?(raw, "=?base64?") and String.ends_with?(raw, "?=") and
          byte_size(raw) >= 11 ->
        inner = binary_part(raw, 9, byte_size(raw) - 11)

        case Base.decode64(inner) do
          {:ok, decoded} -> if String.valid?(decoded), do: {:ok, decoded}, else: :error
          :error -> :error
        end

      true ->
        {:ok, raw}
    end
  end

  @doc "Encodes a value for a header, using the Base64 sentinel when required."
  @spec encode_value(String.t() | integer() | boolean()) :: String.t()
  def encode_value(true), do: "true"
  def encode_value(false), do: "false"
  def encode_value(v) when is_integer(v) and abs(v) <= @max_safe, do: Integer.to_string(v)

  def encode_value(v) when is_binary(v) do
    sentinel? = String.starts_with?(v, "=?base64?") and String.ends_with?(v, "?=")

    if plain_safe?(v) and not sentinel? and String.trim(v) == v,
      do: v,
      else: "=?base64?" <> Base.encode64(v) <> "?="
  end

  defp plain_safe?(v), do: v != "" and field_value?(v) and String.trim(v) == v

  defp field_value?(v),
    do: for(<<c <- v>>, reduce: true, do: (acc -> acc and (c in 0x20..0x7E or c == 0x09)))

  defp token?(""), do: false

  defp token?(v),
    do:
      for(<<c <- v>>,
        reduce: true,
        do: (acc ->
               acc and (c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in ~c"!#$%&'*+-.^_`|~"))
      )

  defp get_in_map(value, []), do: value
  defp get_in_map(%{} = map, [k | rest]), do: get_in_map(Map.get(map, k), rest)
  defp get_in_map(_, _), do: nil

  defp catalog_tools(nil), do: %{}
  defp catalog_tools(catalog), do: Map.get(catalog, :tools) || %{}
  defp catalog_methods(nil), do: %{}
  defp catalog_methods(catalog), do: Map.get(catalog, :methods) || %{}
end
