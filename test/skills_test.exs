defmodule Mcp.Extensions.SkillsTest do
  use ExUnit.Case, async: true
  alias Mcp.Extensions.Skills
  alias Mcp.Core.Catalog

  @ctx %{principal: "reader", grants: [], capabilities: %{}}
  @dir "resources/directory/read"

  defp skill(name, extra \\ %{}) do
    md =
      "---\r\nname: #{name}\r\ndescription: Report\r\nmetadata: {author: Ada}\r\ncustom: [1, true]\r\n---\r\nRésumé\r\n"

    %{uri: "skill://#{name}/SKILL.md", files: Map.put(extra, "SKILL.md", md)}
  end

  defp call(ext, name, params, ctx \\ @ctx), do: ext.methods[name].handler.(params, ctx)

  test "server wires cacheable direct lookup and complete manifest to the exact resource bytes" do
    s = skill("pdf", %{"a b/scan.png" => <<0, 255, 42>>, "read.txt" => "abc"})
    server = Mcp.Server.new(extensions: [Skills.new([s])])
    catalog = server.catalog
    assert catalog.capabilities["resources"]
    assert catalog.capabilities["extensions"][Skills.id()] == %{}
    refute Map.has_key?(catalog.methods, @dir)
    assert catalog.methods["skills/get"].cache

    assert {:ok, %{"skill" => entry}} =
             server.handlers[{:methods, "skills/get"}].(%{"uri" => s.uri}, @ctx)

    assert entry["frontmatter"] == %{
             "name" => "pdf",
             "description" => "Report",
             "metadata" => %{"author" => "Ada"},
             "custom" => [1, true]
           }

    assert length(entry["resources"]) == 3

    for %{"uri" => uri, "digest" => digest, "size" => size} <- entry["resources"] do
      resource = Catalog.resource(catalog, uri)

      assert {:ok, %{"contents" => [content]}} =
               server.handlers[resource.key].(%{"uri" => uri}, @ctx)

      bytes = content["text"] || Base.decode64!(content["blob"])

      assert bytes ==
               Map.fetch!(s.files, URI.decode(String.replace_prefix(uri, "skill://pdf/", "")))

      assert size == byte_size(bytes)
      assert digest == "sha256:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    end
  end

  test "unlisted is directly retrievable, restricted skills require grants on every path" do
    s = Map.merge(skill("private"), %{listed: false, grants: ["read"]})
    ext = Skills.new([s], directory_read: true)
    reader = %{@ctx | grants: ["read"]}
    assert {:ok, %{"skills" => []}} = call(ext, "skills/list", %{}, reader)
    assert {:ok, %{"skill" => _}} = call(ext, "skills/get", %{"uri" => s.uri}, reader)
    refute Catalog.allowed?(hd(ext.resources), @ctx)
    assert Catalog.allowed?(hd(ext.resources), reader)
    assert {:error, -32602, _} = call(ext, "skills/get", %{"uri" => s.uri})
    assert {:error, -32602, _} = call(ext, @dir, %{"uri" => "skill://private"})
    assert {:error, -32602, _} = call(ext, @dir, %{"uri" => s.uri}, reader)
    assert {:error, -32602, _} = call(ext, "skills/get", %{"uri" => "skill://private"}, reader)
    assert {:error, -32602, _} = call(ext, "skills/get", %{})
  end

  test "list is deterministic, scoped to access and consistent with get" do
    a = skill("a")
    b = skill("b")
    ext = Skills.new([b, Map.put(skill("hidden"), :grants, ["staff"]), a], page_size: 1)
    assert {:ok, %{"skills" => [first], "nextCursor" => token}} = call(ext, "skills/list", %{})
    assert first["uri"] == a.uri
    assert {:ok, %{"skill" => ^first}} = call(ext, "skills/get", %{"uri" => a.uri})
    assert {:ok, last} = call(ext, "skills/list", %{"cursor" => token})
    assert Enum.map(last["skills"], & &1["uri"]) == [b.uri]
    refute Map.has_key?(last, "nextCursor")

    for ctx <- [%{@ctx | principal: "other"}, %{@ctx | grants: ["staff"]}] do
      assert {:error, -32602, _} = call(ext, "skills/list", %{"cursor" => token}, ctx)
    end

    for cursor <- [nil, "", "garbage", 42] do
      assert {:error, -32602, _} = call(ext, "skills/list", %{"cursor" => cursor})
    end
  end

  test "directory pages contain only immediate children including empty directories" do
    s = Map.put(skill("a", %{"assets/a b/file.txt" => "ok"}), :directories, ["empty"])
    ext = Skills.new([s], directory_read: true, page_size: 2)
    assert ext.settings == %{"directoryRead" => true}
    root = %{"uri" => "skill://a"}
    assert {:ok, %{"resources" => [md, assets], "nextCursor" => token}} = call(ext, @dir, root)
    assert md == Enum.find(ext.resources, &(&1.definition["uri"] == s.uri)).definition

    assert assets == %{
             "uri" => "skill://a/assets",
             "name" => "assets",
             "mimeType" => "inode/directory"
           }

    assert {:ok, %{"resources" => [%{"name" => "empty"}]}} =
             call(ext, @dir, Map.put(root, "cursor", token))

    assert {:ok, %{"resources" => []}} = call(ext, @dir, %{"uri" => "skill://a/empty"})

    assert {:ok, %{"resources" => [%{"uri" => "skill://a/assets/a%20b"}]}} =
             call(ext, @dir, %{"uri" => assets["uri"]})

    assert {:error, -32602, _} = call(ext, @dir, %{"uri" => assets["uri"], "cursor" => token})
    assert {:error, -32602, _} = call(ext, @dir, %{"uri" => "skill://a/"})
  end

  test "nested manifests include all descendants under a consistent policy" do
    inner = %{skill("b") | uri: "skill://a/path/b/SKILL.md"}
    outer = skill("a")
    ext = Skills.new([outer, inner])

    assert {:ok, %{"skill" => %{"resources" => [_, child]}}} =
             call(ext, "skills/get", %{"uri" => outer.uri})

    assert child["uri"] == inner.uri
    assert_raise ArgumentError, fn -> Skills.new([outer, Map.put(inner, :grants, ["more"])]) end
  end

  test "rejects malformed, ambiguous or escaping snapshots" do
    for path <- ["../bad", "/bad", "x//y", "%2e%2e/bad", "x\\y", "SKILL.md/child", "./x"] do
      assert_raise ArgumentError, fn -> Skills.new([skill("a", %{path => "bad"})]) end
    end

    for md <- ["body", "---\nname: a\n---", "---\nname: b\ndescription: hello\n---"] do
      assert_raise ArgumentError, fn ->
        Skills.new([%{skill("a") | files: %{"SKILL.md" => md}}])
      end
    end

    assert_raise ArgumentError, fn -> Skills.new([skill("a"), skill("a")]) end
    assert_raise ArgumentError, fn -> Skills.new([skill("bad--name")]) end

    assert_raise ArgumentError, fn ->
      Skills.new([skill("a", Map.new(1..512, &{to_string(&1), ""}))])
    end
  end
end
