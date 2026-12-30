defmodule Mcp.BoundariesTest do
  use ExUnit.Case, async: true

  test "wire method registry agrees with the dated TypeScript contract" do
    ts = File.read!("schema/2026-07-28/schema.ts")
    assert ts =~ ~s(export const LATEST_PROTOCOL_VERSION = "#{Mcp.Core.version()}";)

    methods =
      for [_, method] <- Regex.scan(~r/method: "([^"]+)";/, ts),
          not String.starts_with?(method, "notifications/"),
          method not in ~w(roots/list sampling/createMessage elicitation/create),
          do: method

    assert Enum.sort(methods) == Enum.sort(Mcp.Wire.methods())
  end

  test "pure protocol modules have no direct imports from the shell or process APIs" do
    for module <- Application.spec(:mcp_server, :modules),
        String.starts_with?(
          Atom.to_string(module),
          ~w(Elixir.Mcp.Wire Elixir.Mcp.Core Elixir.Mcp.Extensions.Tasks.Lifecycle)
        ) do
      {:ok, {^module, [imports: imports]}} = :beam_lib.chunks(:code.which(module), [:imports])

      for {dep, fun, _} <- imports do
        refute String.starts_with?(
                 Atom.to_string(dep),
                 ~w(Elixir.Mcp.Runtime Elixir.Mcp.Transport Elixir.Mcp.Server Elixir.Plug Elixir.Task Elixir.GenServer)
               )

        refute dep in [
                 File,
                 IO,
                 Process,
                 Registry,
                 System,
                 :ets,
                 :gen_tcp,
                 :ssl,
                 :file,
                 :persistent_term
               ]

        refute dep == :erlang and
                 fun in [
                   :send,
                   :spawn,
                   :system_time,
                   :monotonic_time,
                   :self,
                   :get,
                   :put,
                   :make_ref
                 ]
      end
    end
  end
end
