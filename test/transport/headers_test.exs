defmodule Mcp.Transport.HTTP.HeadersTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Mcp.Transport.HTTP.Headers

  @meta %{
    "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities" => %{}
  }

  @schema %{
    "type" => "object",
    "properties" => %{
      "region" => %{"type" => "string", "x-mcp-header" => "Region"},
      "count" => %{"type" => "integer", "x-mcp-header" => "Count"},
      "flag" => %{"type" => "boolean", "x-mcp-header" => "Flag"},
      "nested" => %{
        "type" => "object",
        "properties" => %{"tenant" => %{"type" => "string", "x-mcp-header" => "Tenant"}}
      },
      "list" => %{
        "type" => "array",
        "items" => %{"type" => "string", "x-mcp-header" => "Ignored"}
      },
      "query" => %{"type" => "string"}
    }
  }

  @catalog %{
    tools: %{"sql" => %{definition: %{"name" => "sql", "inputSchema" => @schema}}},
    methods: %{"tasks/get" => %{name_field: "taskId"}, "custom/ping" => %{}}
  }

  defp body(method, params),
    do: %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => Map.put(params, "_meta", @meta)
    }

  defp base(method), do: [{"mcp-protocol-version", "2026-07-28"}, {"mcp-method", method}]

  defp call(args), do: body("tools/call", %{"name" => "sql", "arguments" => args})

  test "accepts matching standard headers" do
    assert :ok = Headers.validate(base("tools/list"), body("tools/list", %{}), @catalog)

    assert :ok =
             Headers.validate(
               base("resources/read") ++ [{"mcp-name", "file:///a"}],
               body("resources/read", %{"uri" => "file:///a"}),
               @catalog
             )

    assert :ok =
             Headers.validate(
               base("prompts/get") ++ [{"mcp-name", "p"}],
               body("prompts/get", %{"name" => "p"}),
               @catalog
             )
  end

  test "requires protocol version header and matching value" do
    assert {:error, -32020, msg} =
             Headers.validate([{"mcp-method", "tools/list"}], body("tools/list", %{}), @catalog)

    assert msg =~ "MCP-Protocol-Version"

    headers = [{"mcp-protocol-version", "2025-11-25"}, {"mcp-method", "tools/list"}]
    assert {:error, -32020, _} = Headers.validate(headers, body("tools/list", %{}), @catalog)
  end

  test "missing body version is left to the runtime" do
    msg = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list", "params" => %{}}
    assert :ok = Headers.validate(base("tools/list"), msg, @catalog)
  end

  test "requires Mcp-Method equal to body method, case-sensitively" do
    assert {:error, -32020, _} =
             Headers.validate(
               [{"mcp-protocol-version", "2026-07-28"}],
               body("tools/list", %{}),
               @catalog
             )

    assert {:error, -32020, _} =
             Headers.validate(base("Tools/List"), body("tools/list", %{}), @catalog)

    assert {:error, -32020, _} =
             Headers.validate(
               base("tools/list") ++ [{"mcp-method", "tools/list"}],
               body("tools/list", %{}),
               @catalog
             )
  end

  test "header names compare case-insensitively" do
    headers = [{"MCP-Protocol-Version", "2026-07-28"}, {"Mcp-Method", "tools/list"}]
    assert :ok = Headers.validate(headers, body("tools/list", %{}), @catalog)
  end

  test "Mcp-Name required and compared after Base64 decoding" do
    msg = call(%{})
    assert {:error, -32020, _} = Headers.validate(base("tools/call"), msg, @catalog)

    assert {:error, -32020, _} =
             Headers.validate(base("tools/call") ++ [{"mcp-name", "other"}], msg, @catalog)

    assert :ok = Headers.validate(base("tools/call") ++ [{"mcp-name", "sql"}], msg, @catalog)

    assert :ok =
             Headers.validate(
               base("tools/call") ++ [{"mcp-name", "=?base64?c3Fs?="}],
               msg,
               @catalog
             )

    assert {:error, -32020, _} =
             Headers.validate(
               base("tools/call") ++ [{"mcp-name", "=?base64?!!?="}],
               msg,
               @catalog
             )
  end

  test "non-ASCII names must be Base64 encoded" do
    msg = body("prompts/get", %{"name" => "grüße"})

    assert {:error, -32020, _} =
             Headers.validate(base("prompts/get") ++ [{"mcp-name", "grüße"}], msg, @catalog)

    assert :ok =
             Headers.validate(
               base("prompts/get") ++ [{"mcp-name", Headers.encode_value("grüße")}],
               msg,
               @catalog
             )
  end

  test "extension methods use catalog name_field" do
    msg = body("tasks/get", %{"taskId" => "t-1"})
    assert {:error, -32020, _} = Headers.validate(base("tasks/get"), msg, @catalog)
    assert :ok = Headers.validate(base("tasks/get") ++ [{"mcp-name", "t-1"}], msg, @catalog)
    assert :ok = Headers.validate(base("custom/ping"), body("custom/ping", %{}), @catalog)
  end

  describe "Mcp-Param mirrors" do
    defp with_name(extra), do: base("tools/call") ++ [{"mcp-name", "sql"} | extra]

    test "required when the argument is present and must match" do
      msg = call(%{"region" => "us-west1", "query" => "x"})
      assert {:error, -32020, m} = Headers.validate(with_name([]), msg, @catalog)
      assert m =~ "Mcp-Param-Region"
      assert :ok = Headers.validate(with_name([{"mcp-param-region", "us-west1"}]), msg, @catalog)

      assert {:error, -32020, _} =
               Headers.validate(with_name([{"mcp-param-region", "eu"}]), msg, @catalog)
    end

    test "not expected when argument absent or null, rejected if sent anyway" do
      assert :ok = Headers.validate(with_name([]), call(%{"region" => nil}), @catalog)

      assert {:error, -32020, _} =
               Headers.validate(with_name([{"mcp-param-region", "x"}]), call(%{}), @catalog)
    end

    test "integers compare numerically and booleans lowercase" do
      msg = call(%{"count" => 42, "flag" => true})

      assert :ok =
               Headers.validate(
                 with_name([{"mcp-param-count", "42.0"}, {"mcp-param-flag", "true"}]),
                 msg,
                 @catalog
               )

      assert {:error, -32020, _} =
               Headers.validate(
                 with_name([{"mcp-param-count", "41"}, {"mcp-param-flag", "true"}]),
                 msg,
                 @catalog
               )

      assert {:error, -32020, _} =
               Headers.validate(
                 with_name([{"mcp-param-count", "42"}, {"mcp-param-flag", "True"}]),
                 msg,
                 @catalog
               )
    end

    test "nested properties reachable via properties chain" do
      msg = call(%{"nested" => %{"tenant" => "acme"}})
      assert {:error, -32020, _} = Headers.validate(with_name([]), msg, @catalog)
      assert :ok = Headers.validate(with_name([{"mcp-param-tenant", "acme"}]), msg, @catalog)
    end

    test "invalid characters rejected, Base64 values decoded" do
      msg = call(%{"region" => " padded "})

      assert {:error, -32020, _} =
               Headers.validate(with_name([{"mcp-param-region", "bad\u0001"}]), msg, @catalog)

      assert :ok =
               Headers.validate(
                 with_name([{"mcp-param-region", "=?base64?IHBhZGRlZCA=?="}]),
                 msg,
                 @catalog
               )
    end

    test "unknown tools and unrecognized params are not checked here" do
      msg = body("tools/call", %{"name" => "missing", "arguments" => %{}})

      assert :ok =
               Headers.validate(
                 base("tools/call") ++ [{"mcp-name", "missing"}, {"mcp-param-x", "y"}],
                 msg,
                 @catalog
               )
    end
  end

  test "annotations only via properties chains" do
    assert Headers.header_annotations(@schema) |> Enum.sort() ==
             Enum.sort([
               {"Count", ["count"]},
               {"Flag", ["flag"]},
               {"Tenant", ["nested", "tenant"]},
               {"Region", ["region"]}
             ])
  end

  test "validate_annotations" do
    assert {:error, _} = Headers.validate_annotations(@schema)

    assert :ok =
             Headers.validate_annotations(
               update_in(@schema["properties"], &Map.delete(&1, "list"))
             )

    field = %{"type" => "string", "x-mcp-header" => "Region"}

    for schema <- [
          %{"items" => field},
          %{"oneOf" => [%{"properties" => %{"x" => field}}]},
          %{"$defs" => %{"alias" => field}}
        ] do
      assert {:error, _} = Headers.validate_annotations(schema)
    end

    dup = %{
      "properties" => %{
        "a" => %{"type" => "string", "x-mcp-header" => "X"},
        "b" => %{"type" => "string", "x-mcp-header" => "x"}
      }
    }

    assert {:error, _} = Headers.validate_annotations(dup)

    assert {:error, _} =
             Headers.validate_annotations(%{
               "properties" => %{"a" => %{"type" => "number", "x-mcp-header" => "A"}}
             })

    assert {:error, _} =
             Headers.validate_annotations(%{
               "properties" => %{"a" => %{"type" => "string", "x-mcp-header" => "A B"}}
             })
  end

  test "spec encoding examples" do
    assert Headers.encode_value("us-west1") == "us-west1"
    assert Headers.encode_value("Hello, 世界") == "=?base64?SGVsbG8sIOS4lueVjA==?="
    assert Headers.encode_value(" padded ") == "=?base64?IHBhZGRlZCA=?="
    assert Headers.encode_value("line1\nline2") == "=?base64?bGluZTEKbGluZTI=?="
    assert Headers.encode_value("=?base64?literal?=") == "=?base64?PT9iYXNlNjQ/bGl0ZXJhbD89?="
    assert Headers.encode_value(-7) == "-7"
    assert Headers.encode_value(false) == "false"
  end

  property "encode then decode round-trips any string" do
    check all(value <- string(:printable)) do
      assert {:ok, ^value} = Headers.decode_value(Headers.encode_value(value))
    end
  end
end
