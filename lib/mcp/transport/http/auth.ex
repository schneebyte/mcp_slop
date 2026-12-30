defmodule Mcp.Transport.HTTP.Auth do
  @moduledoc """
  OAuth 2.1 resource-server ingress for Streamable HTTP.

  The SDK never runs an authorization server and never forwards caller tokens:
  only the verified principal and grants reach the runtime.

  Configuration (keyword or map) passed as the HTTP plug's `:auth` option:

    * `:resource` (required) - canonical server URI, e.g. `"https://mcp.example.com/mcp"`
    * `:authorization_servers` (required) - list of issuer URIs
    * `:verify` (required) - `fn token -> {:ok, claims} | {:error, reason}`; claims is a
      map with `:subject` (or `"sub"`), `:audience` (or `"aud"`, string or list) and
      `:scopes` (list, or `"scope"` space-separated string). Expiry and signature checks
      belong to the verifier.
    * `:scopes_supported` - advertised in metadata
    * `:required_scopes` - scopes required for every request
    * `:scopes_for` - `fn method, params -> [scope] end` extra scopes required for one
      operation; all missing scopes are challenged together
    * `:resource_metadata_url` - override the derived well-known URL
    * `:metadata` - extra RFC 9728 fields merged into the document
    * `:grants` - `fn claims -> [grant] end`, default the token scopes
  """

  @well_known "/.well-known/oauth-protected-resource"

  @type config :: %{
          required(:resource) => String.t(),
          required(:authorization_servers) => [String.t()],
          required(:verify) => (String.t() -> {:ok, map()} | {:error, term()}),
          optional(atom()) => term()
        }

  @doc "Normalizes and checks auth configuration. Raises on missing keys."
  @spec new(keyword() | map() | nil) :: config() | nil
  def new(nil), do: nil

  def new(opts) do
    config = Map.new(opts)

    for key <- [:resource, :authorization_servers, :verify], not Map.has_key?(config, key) do
      raise ArgumentError, "auth option #{inspect(key)} is required"
    end

    uri = URI.parse(config.resource)

    unless uri.scheme in ["http", "https"] and is_binary(uri.host) and is_nil(uri.fragment) do
      raise ArgumentError, "auth :resource must be an absolute http(s) URI without fragment"
    end

    config
    |> Map.put_new(:required_scopes, [])
    |> Map.put_new(:resource_metadata_url, metadata_url(config.resource))
  end

  @doc "Derives the path-specific RFC 9728 well-known URL for a resource."
  @spec metadata_url(String.t()) :: String.t()
  def metadata_url(resource) do
    uri = URI.parse(resource)
    path = if uri.path in [nil, "/"], do: "", else: String.trim_trailing(uri.path, "/")
    URI.to_string(%{uri | path: @well_known <> path, query: nil, fragment: nil})
  end

  @doc "Request paths at which metadata for this resource is served."
  @spec metadata_paths(config()) :: [String.t()]
  def metadata_paths(config) do
    [URI.parse(config.resource_metadata_url).path, @well_known] |> Enum.uniq()
  end

  @doc "The RFC 9728 protected resource metadata document."
  @spec metadata(config()) :: map()
  def metadata(config) do
    base = %{
      "resource" => config.resource,
      "authorization_servers" => config.authorization_servers,
      "bearer_methods_supported" => ["header"]
    }

    base =
      case Map.get(config, :scopes_supported) do
        nil -> base
        scopes -> Map.put(base, "scopes_supported", scopes)
      end

    Map.merge(base, Map.get(config, :metadata, %{}))
  end

  @doc """
  Authenticates from request headers before any body is executed.

  Returns `{:ok, %{principal: _, grants: _, scopes: _}}` or
  `{:error, status, www_authenticate}`.
  """
  @spec authenticate(config(), [{String.t(), String.t()}]) ::
          {:ok, map()} | {:error, 401 | 403 | 400, String.t()}
  def authenticate(config, headers) do
    case for({"authorization", v} <- headers, do: v) do
      [] ->
        {:error, 401, challenge(config, scope: config.required_scopes)}

      [value] ->
        case parse_bearer(value) do
          {:ok, token} ->
            verify(config, token)

          :error ->
            {:error, 401,
             challenge(config, error: "invalid_request", scope: config.required_scopes)}
        end

      _many ->
        {:error, 400, challenge(config, error: "invalid_request")}
    end
  end

  defp parse_bearer(value) do
    case String.split(String.trim(value), ~r/\s+/, parts: 2) do
      [scheme, token] ->
        if String.downcase(scheme) == "bearer" and token != "" and
             not String.contains?(token, " "),
           do: {:ok, token},
           else: :error

      _ ->
        :error
    end
  end

  defp verify(config, token) do
    result =
      try do
        config.verify.(token)
      rescue
        _ -> {:error, :verifier_crashed}
      end

    with {:ok, claims} when is_map(claims) <- result,
         true <- audience_ok?(config.resource, audience(claims)) do
      scopes = scopes(claims)

      case missing(config.required_scopes, scopes) do
        [] ->
          grants = if f = Map.get(config, :grants), do: f.(claims), else: scopes
          {:ok, %{principal: subject(claims), grants: grants, scopes: scopes}}

        _ ->
          {:error, 403, insufficient(config, config.required_scopes)}
      end
    else
      _ -> {:error, 401, challenge(config, error: "invalid_token", scope: config.required_scopes)}
    end
  end

  @doc """
  Checks per-operation scopes after the body is decoded. Returns `:ok` or
  `{:error, 403, www_authenticate}` naming every scope the operation needs.
  """
  @spec authorize_operation(config() | nil, map() | nil, String.t(), map()) ::
          :ok | {:error, 403, String.t()}
  def authorize_operation(nil, _identity, _method, _params), do: :ok

  def authorize_operation(config, identity, method, params) do
    case Map.get(config, :scopes_for) do
      nil ->
        :ok

      fun ->
        needed = Enum.uniq(config.required_scopes ++ List.wrap(fun.(method, params)))

        case missing(needed, identity.scopes) do
          [] -> :ok
          _ -> {:error, 403, insufficient(config, needed)}
        end
    end
  end

  defp insufficient(config, scopes),
    do: challenge(config, error: "insufficient_scope", scope: scopes)

  @doc "Builds a `WWW-Authenticate` Bearer challenge."
  @spec challenge(config(), keyword()) :: String.t()
  def challenge(config, opts \\ []) do
    params =
      [
        {"error", opts[:error]},
        {"scope",
         case(opts[:scope],
           do: (
             nil -> nil
             [] -> nil
             s -> Enum.join(s, " ")
           )
         )},
        {"resource_metadata", config.resource_metadata_url},
        {"error_description", opts[:description]}
      ]
      |> Enum.reject(fn {_, v} -> is_nil(v) end)
      |> Enum.map_join(", ", fn {k, v} -> ~s(#{k}="#{escape(v)}") end)

    "Bearer " <> params
  end

  defp escape(v), do: v |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")

  defp missing(required, granted), do: Enum.reject(required, &(&1 in granted))

  defp claim(claims, atom, string), do: Map.get(claims, atom, Map.get(claims, string))

  defp subject(claims), do: to_string(claim(claims, :subject, "sub") || "anonymous")

  defp audience(claims), do: claim(claims, :audience, "aud")

  defp scopes(claims) do
    case claim(claims, :scopes, "scope") do
      s when is_binary(s) -> String.split(s, " ", trim: true)
      l when is_list(l) -> l
      _ -> []
    end
  end

  @doc "RFC 8707 audience check, tolerant of scheme/host case and a trailing slash."
  @spec audience_ok?(String.t(), term()) :: boolean()
  def audience_ok?(resource, aud) when is_binary(aud), do: normalize(aud) == normalize(resource)

  def audience_ok?(resource, aud) when is_list(aud),
    do: Enum.any?(aud, &audience_ok?(resource, &1))

  def audience_ok?(_resource, _aud), do: false

  defp normalize(uri) do
    parsed = URI.parse(uri)
    path = if parsed.path in [nil, "/"], do: "", else: String.trim_trailing(parsed.path, "/")

    %{
      parsed
      | scheme: parsed.scheme && String.downcase(parsed.scheme),
        host: parsed.host && String.downcase(parsed.host),
        path: path
    }
    |> URI.to_string()
  end
end
