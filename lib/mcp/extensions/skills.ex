defmodule Mcp.Extensions.Skills do
  @moduledoc """
  Publishes immutable Skills snapshots through MCP Resources.

      Skills.new([
        %{uri: "skill://reports/SKILL.md",
          files: %{"SKILL.md" => markdown, "templates/sample.txt" => sample},
          directories: ["empty"], grants: ["reports"], listed: false}
      ], directory_read: true, page_size: 50)

  File keys and optional empty directories are relative, unescaped paths.
  Values are raw bytes. Supply nested skills separately with the same grants.
  Set listed to false to omit a skill from skills/list only. Use grants to
  restrict all access, including resource reads.
  """
  alias Mcp.Core.Catalog

  @id "io.modelcontextprotocol/skills"

  def id, do: @id

  def new(skills, opts \\ []) when is_list(skills) do
    opts = Keyword.validate!(opts, directory_read: false, page_size: 100)
    size = opts[:page_size]

    unless skills != [] and is_integer(size) and size > 0 and is_boolean(opts[:directory_read]),
      do: raise(ArgumentError, "expected skills, positive page_size and boolean directory_read")

    snapshots = Enum.map(skills, &snapshot/1)
    files = Enum.flat_map(snapshots, & &1.files) |> Enum.sort_by(& &1.definition["uri"])
    dirs = directories(snapshots, files)

    entries =
      Map.new(snapshots, fn skill ->
        children =
          Enum.filter(files, &String.starts_with?(&1.definition["uri"], skill.root <> "/"))

        manifest = Enum.map(children, & &1.manifest)

        if length(manifest) > 512 or Enum.sum_by(manifest, & &1["size"]) > 16_777_216,
          do: raise(ArgumentError, "skill exceeds manifest limits")

        entry = %{"uri" => skill.uri, "frontmatter" => skill.frontmatter, "resources" => manifest}
        {skill.uri, %{value: entry, grants: skill.grants, listed: skill.listed}}
      end)

    methods = %{
      "skills/list" =>
        method(fn params, ctx ->
          entries
          |> Map.values()
          |> Enum.filter(&(&1.listed and Catalog.allowed?(&1, ctx)))
          |> Enum.map(& &1.value)
          |> page("skills", params, ctx, size)
        end),
      "skills/get" =>
        method(fn params, ctx ->
          with {:ok, entry} <- lookup(entries, params, ctx), do: {:ok, %{"skill" => entry.value}}
        end)
    }

    read =
      method(fn params, ctx ->
        with {:ok, dir} <- lookup(dirs, params, ctx),
             do: page(dir.children, "resources", params, ctx, size)
      end)

    %{
      id: @id,
      resources: Enum.map(files, &Map.delete(&1, :manifest)),
      settings: if(opts[:directory_read], do: %{"directoryRead" => true}, else: %{}),
      methods:
        if(opts[:directory_read],
          do: Map.put(methods, "resources/directory/read", read),
          else: methods
        )
    }
  end

  defp method(handler), do: %{handler: handler, cache: true, capability_required: false}

  defp lookup(index, params, ctx) do
    entry = index[params["uri"]]
    if Catalog.allowed?(entry, ctx), do: {:ok, entry}, else: {:error, -32602, "Unknown URI"}
  end

  defp page(values, field, params, ctx, size) do
    sorted = Enum.sort_by(values, & &1["uri"])
    scope = {field, params["uri"], ctx.principal, Enum.sort(ctx.grants), size, sorted}
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(scope, [:deterministic]))

    cursor = fn uri ->
      :crypto.hash(:sha256, [digest, uri]) |> Base.url_encode64(padding: false)
    end

    rest =
      case Map.fetch(params, "cursor") do
        :error ->
          sorted

        {:ok, token} ->
          Enum.drop_while(sorted, &(cursor.(&1["uri"]) != token)) |> Enum.drop(1)
      end

    case Enum.split(rest, size) do
      {[], []} when is_map_key(params, "cursor") -> {:error, -32602, "Invalid cursor"}
      {items, []} -> {:ok, %{field => items}}
      {items, _} -> {:ok, %{field => items, "nextCursor" => cursor.(List.last(items)["uri"])}}
    end
  end

  defp snapshot(%{uri: uri, files: %{"SKILL.md" => markdown} = files} = skill) do
    fm = frontmatter(markdown)
    root = String.replace_suffix(uri, "/SKILL.md", "")

    unless uri == root <> "/SKILL.md" and
             Regex.match?(~r/\Askill:\/\/[A-Za-z0-9._~-]+(?:\/[A-Za-z0-9._~-]+)*\z/, root) and
             List.last(String.split(root, "/")) == fm["name"],
           do: raise(ArgumentError, "invalid skill URI or mismatched name")

    segments(String.replace_prefix(root, "skill://", ""))
    grants = Map.get(skill, :grants, [])
    listed = Map.get(skill, :listed, true)

    unless is_list(grants) and Enum.all?(grants, &is_binary/1) and is_boolean(listed),
      do: raise(ArgumentError, "invalid grants or listed setting")

    dirs = Enum.map(Map.get(skill, :directories, []), &join(root, &1))

    resources =
      Enum.map(files, fn {path, bytes} ->
        file(join(root, path), path, bytes, grants, fm)
      end)

    %{
      root: root,
      uri: uri,
      frontmatter: fm,
      files: resources,
      dirs: dirs,
      grants: Enum.sort(grants),
      listed: listed
    }
  end

  defp snapshot(_), do: raise(ArgumentError, "expected URI and files including SKILL.md")

  defp frontmatter(bytes) do
    with true <- is_binary(bytes) and String.valid?(bytes),
         [_, yaml] <- Regex.run(~r/\A---[ \t]*\r?\n(.*?)^---[ \t]*\r?(?:\n|\z)/ms, bytes),
         {:ok, [%{"name" => name, "description" => desc} = fm]} <-
           YamlElixir.read_all_from_string(yaml),
         true <-
           is_binary(name) and byte_size(name) <= 64 and
             Regex.match?(~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/, name),
         true <- is_binary(desc) and String.trim(desc) != "" and String.length(desc) <= 1024,
         true <- valid_optional_fields?(fm) and json?(fm) do
      fm
    else
      _ -> raise ArgumentError, "invalid SKILL.md frontmatter"
    end
  end

  defp valid_optional_fields?(fm) do
    Enum.all?(fm, fn
      {"metadata", values} ->
        is_map(values) and Enum.all?(values, fn {_, value} -> is_binary(value) end)

      {"compatibility", value} ->
        is_binary(value) and String.length(value) in 1..500

      {key, value} when key in ["license", "allowed-tools"] ->
        is_binary(value)

      _ ->
        true
    end)
  end

  defp json?(map) when is_map(map), do: Enum.all?(map, fn {k, v} -> is_binary(k) and json?(v) end)
  defp json?(list) when is_list(list), do: Enum.all?(list, &json?/1)
  defp json?(v), do: is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v)

  defp segments(path) do
    parts = String.split(path, "/")

    if not String.valid?(path) or Regex.match?(~r/[\\%\x00-\x1f\x7f]/, path) or
         Enum.any?(parts, &(&1 in ["", ".", ".."])),
       do: raise(ArgumentError, "invalid skill path")

    parts
  end

  defp join(root, path),
    do:
      root <>
        "/" <>
        Enum.map_join(segments(path), "/", &URI.encode(&1, fn c -> URI.char_unreserved?(c) end))

  defp file(uri, path, bytes, grants, fm) do
    mime =
      case Path.extname(path) do
        ".md" -> "text/markdown"
        ".txt" -> "text/plain"
        ".json" -> "application/json"
        ".png" -> "image/png"
        _ -> "application/octet-stream"
      end

    base = %{"uri" => uri, "mimeType" => mime}

    info =
      if path == "SKILL.md",
        do: Map.take(fm, ["name", "description"]),
        else: %{"name" => Path.basename(path)}

    contents =
      if String.valid?(bytes) and mime != "application/octet-stream" and mime != "image/png",
        do: Map.put(base, "text", bytes),
        else: Map.put(base, "blob", Base.encode64(bytes))

    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    %{
      definition: Map.merge(base, info) |> Map.put("size", byte_size(bytes)),
      grants: grants,
      manifest: %{"uri" => uri, "size" => byte_size(bytes), "digest" => digest},
      handler: fn _, _ -> {:ok, %{"contents" => [contents]}} end
    }
  end

  # Ancestors within the enclosing skill share one access policy and manifest.
  defp directories(skills, files) do
    roots = Enum.map(skills, & &1.root)
    uris = Enum.map(files, & &1.definition["uri"])
    if length(Enum.uniq(uris)) != length(uris), do: raise(ArgumentError, "duplicate skill file")

    dirs =
      Enum.reduce(skills, %{}, fn skill, acc ->
        outer =
          roots
          |> Enum.filter(&String.starts_with?(skill.root <> "/", &1 <> "/"))
          |> Enum.min_by(&byte_size/1)

        paths = skill.dirs ++ Enum.map(skill.files, &Path.dirname(&1.definition["uri"]))
        Enum.reduce(paths, acc, &add_dir(&2, &1, outer, skill.grants))
      end)

    if Enum.any?(uris, &Map.has_key?(dirs, &1)),
      do: raise(ArgumentError, "file conflicts with directory")

    children =
      Enum.map(dirs, fn {uri, _} ->
        %{"uri" => uri, "name" => URI.decode(Path.basename(uri)), "mimeType" => "inode/directory"}
      end) ++ Enum.map(files, & &1.definition)

    groups = Enum.group_by(children, &Path.dirname(&1["uri"]))

    Map.new(dirs, fn {uri, grants} ->
      {uri, %{grants: grants, children: Map.get(groups, uri, [])}}
    end)
  end

  defp add_dir(dirs, uri, root, grants) do
    case Map.fetch(dirs, uri) do
      {:ok, ^grants} ->
        dirs

      {:ok, _} ->
        raise ArgumentError, "nested skills must share grants"

      :error ->
        dirs = Map.put(dirs, uri, grants)
        if uri == root, do: dirs, else: add_dir(dirs, Path.dirname(uri), root, grants)
    end
  end
end
