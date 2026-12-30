defmodule Mcp.Extensions.Tasks.Store do
  @moduledoc false
  alias Mcp.Extensions.Tasks.Lifecycle

  # One snapshot per handle. A crash before rename leaves only an ignored
  # staging file. Sync the directory entry before exposing a new revision.
  def open(path) do
    dir = Path.expand(path)
    File.mkdir_p!(dir)
    :yes = :global.register_name({__MODULE__, node(), dir}, self())
    Code.ensure_loaded!(Lifecycle)
    File.rm(Path.join(dir, ".staging"))

    for name <- File.ls!(dir), String.ends_with?(name, ".task"), into: %{} do
      task =
        %Lifecycle{detail: %{"taskId" => id}} =
        dir |> Path.join(name) |> File.read!() |> :erlang.binary_to_term([:safe])

      true = name == id <> ".task"
      {id, task}
    end
  end

  def put(dir, task) do
    stage = Path.join(dir, ".staging")
    File.write!(stage, :erlang.term_to_binary(task), [:sync])
    File.rename!(stage, filename(dir, task.detail["taskId"]))
    sync(dir)
  end

  def delete(dir, id) do
    File.rm!(filename(dir, id))
    sync(dir)
  end

  defp filename(dir, id), do: Path.join(dir, id <> ".task")

  defp sync(dir) do
    {:ok, fd} = :file.open(dir, [:raw, :read, :directory])

    try do
      :ok = :file.sync(fd)
    after
      :file.close(fd)
    end
  end
end
