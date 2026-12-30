defmodule Mcp.Transport.HTTP.AuthTest do
  use ExUnit.Case, async: true

  alias Mcp.Transport.HTTP.Auth

  @resource "https://mcp.example.com/mcp"

  defp config(extra \\ []) do
    Auth.new(
      [
        resource: @resource,
        authorization_servers: ["https://auth.example.com"],
        scopes_supported: ["mcp:read", "mcp:write"],
        required_scopes: ["mcp:read"],
        verify: fn
          "good" ->
            {:ok, %{subject: "alice", audience: @resource, scopes: ["mcp:read"]}}

          "writer" ->
            {:ok,
             %{
               "sub" => "bob",
               "aud" => ["other", "HTTPS://MCP.example.com/mcp/"],
               "scope" => "mcp:read mcp:write"
             }}

          "wrong-aud" ->
            {:ok, %{subject: "eve", audience: "https://evil.example.com", scopes: ["mcp:read"]}}

          "no-scope" ->
            {:ok, %{subject: "carol", audience: @resource, scopes: []}}

          "boom" ->
            raise "verifier bug"

          _ ->
            {:error, :invalid}
        end
      ] ++ extra
    )
  end

  test "derives path-specific metadata URL and paths" do
    assert Auth.metadata_url(@resource) ==
             "https://mcp.example.com/.well-known/oauth-protected-resource/mcp"

    assert Auth.metadata_url("https://mcp.example.com") ==
             "https://mcp.example.com/.well-known/oauth-protected-resource"

    assert Auth.metadata_paths(config()) == [
             "/.well-known/oauth-protected-resource/mcp",
             "/.well-known/oauth-protected-resource"
           ]
  end

  test "metadata document" do
    assert %{
             "resource" => @resource,
             "authorization_servers" => ["https://auth.example.com"],
             "scopes_supported" => ["mcp:read", "mcp:write"],
             "bearer_methods_supported" => ["header"]
           } = Auth.metadata(config())
  end

  test "rejects invalid configuration" do
    assert_raise ArgumentError, fn -> Auth.new(resource: @resource) end

    assert_raise ArgumentError, fn ->
      Auth.new(resource: "mcp.example.com", authorization_servers: [], verify: & &1)
    end

    assert_raise ArgumentError, fn ->
      Auth.new(resource: @resource <> "#frag", authorization_servers: [], verify: & &1)
    end
  end

  test "missing token gets 401 challenge with resource metadata and scope" do
    assert {:error, 401, challenge} = Auth.authenticate(config(), [])

    assert challenge ==
             ~s(Bearer scope="mcp:read", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp")
  end

  test "invalid, crashing or wrong-audience tokens get 401 invalid_token" do
    for token <- ["nope", "boom", "wrong-aud"] do
      assert {:error, 401, challenge} =
               Auth.authenticate(config(), [{"authorization", "Bearer " <> token}])

      assert challenge =~ ~s(error="invalid_token")
      assert challenge =~ "resource_metadata="
    end
  end

  test "non-bearer scheme is rejected" do
    assert {:error, 401, c} =
             Auth.authenticate(config(), [{"authorization", "Basic Zm9vOmJhcg=="}])

    assert c =~ "invalid_request"

    assert {:error, 400, _} =
             Auth.authenticate(config(), [
               {"authorization", "Bearer a"},
               {"authorization", "Bearer b"}
             ])
  end

  test "valid token yields principal and grants, never the token" do
    assert {:ok, identity} = Auth.authenticate(config(), [{"authorization", "Bearer good"}])
    assert identity == %{principal: "alice", grants: ["mcp:read"], scopes: ["mcp:read"]}

    assert {:ok, %{principal: "bob", scopes: ["mcp:read", "mcp:write"]}} =
             Auth.authenticate(config(), [{"authorization", "bearer writer"}])
  end

  test "custom grants mapping" do
    cfg = config(grants: fn claims -> ["user:" <> claims.subject] end)

    assert {:ok, %{grants: ["user:alice"]}} =
             Auth.authenticate(cfg, [{"authorization", "Bearer good"}])
  end

  test "insufficient global scope gets 403 insufficient_scope" do
    assert {:error, 403, challenge} =
             Auth.authenticate(config(), [{"authorization", "Bearer no-scope"}])

    assert challenge =~ ~s(error="insufficient_scope")
    assert challenge =~ ~s(scope="mcp:read")
  end

  test "per-operation scopes challenged together" do
    cfg =
      config(
        scopes_for: fn
          "tools/call", %{"name" => "write"} -> ["mcp:write", "files:write"]
          _, _ -> []
        end
      )

    {:ok, reader} = Auth.authenticate(cfg, [{"authorization", "Bearer good"}])
    assert :ok = Auth.authorize_operation(cfg, reader, "tools/list", %{})

    assert {:error, 403, c} =
             Auth.authorize_operation(cfg, reader, "tools/call", %{"name" => "write"})

    assert c =~ ~s(scope="mcp:read mcp:write files:write")
    assert :ok = Auth.authorize_operation(nil, nil, "tools/call", %{})
  end

  test "audience comparison" do
    assert Auth.audience_ok?(@resource, "https://MCP.EXAMPLE.COM/mcp")
    assert Auth.audience_ok?(@resource, ["x", @resource <> "/"])
    refute Auth.audience_ok?(@resource, "https://mcp.example.com/other")
    refute Auth.audience_ok?(@resource, nil)
  end

  test "challenge escapes quotes" do
    assert Auth.challenge(config(), description: ~s(bad "x")) =~
             ~s(error_description="bad \\"x\\"")
  end
end
