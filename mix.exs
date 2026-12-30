defmodule Mcp.MixProject do
  use Mix.Project

  def project do
    otp =
      Path.join([
        List.to_string(:code.root_dir()),
        "releases",
        System.otp_release(),
        "OTP_VERSION"
      ])
      |> File.read!()
      |> String.trim()

    if otp != "29.2.1", do: Mix.raise("MCP requires Erlang/OTP 29.2.1, got #{otp}")

    [
      app: :mcp_server,
      test_ignore_filters: ["test/transport/support.ex"],
      version: "0.1.0",
      elixir: "== 1.20.5",
      deps: [
        {:jsv, "~> 0.11"},
        {:plug, "~> 1.16"},
        {:bandit, "~> 1.6", only: [:dev, :test]},
        {:yaml_elixir, "~> 2.11"},
        {:stream_data, "~> 1.1", only: :test}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto], mod: {Mcp.Application, []}]
end
