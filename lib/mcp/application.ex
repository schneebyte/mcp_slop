defmodule Mcp.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_, _) do
    children = [
      {Task.Supervisor,
       name: Mcp.Workers, max_children: Application.get_env(:mcp_server, :max_workers, 128)},
      {Registry, keys: :duplicate, name: Mcp.Listeners}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Mcp.Supervisor)
  end
end
