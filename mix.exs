defmodule Swarmclaw.MixProject do
  use Mix.Project

  def project do
    [
      app: :swarmclaw,
      version: "0.1.0",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :crypto, :ssl],
      mod: {Swarmclaw.Application, []}
    ]
  end

  defp aliases do
    [
      "ecto.setup": ["ecto.create", "ecto.migrate"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      # HTTP Client for Providers
      {:req, "~> 0.4.0"},
      # Database
      {:ecto_sql, "~> 3.10"},
      {:ecto_sqlite3, "~> 0.13"},
      # Gateway
      {:plug_cowboy, "~> 2.7"},
      {:plug, "~> 1.15"},
      # Encoding
      {:jason, "~> 1.4"},
      # Telemetry
      {:telemetry, "~> 1.2"},
      {:telemetry_poller, "~> 1.0"},
      {:telemetry_metrics, "~> 1.0"}
    ]
  end
end
