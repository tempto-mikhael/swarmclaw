defmodule Swarmclaw.Application do
  @moduledoc """
  The main Application module that specifies the OTP supervision tree.
  All recovery and crash logic is tied to these supervisors.
  """
  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    Logger.info("Starting Swarmclaw.Application supervision tree...")

    # Install credential-scrubbing log filter (defense in depth)
    :logger.add_primary_filter(
      :credential_scrub,
      {&Swarmclaw.Security.LogSanitizer.filter/2, []}
    )

    # Optional Telemetry setup
    Swarmclaw.Observability.Telemetry.setup()

    children = [
      # Registry for looking up internal processes by unique identifiers
      {Registry, keys: :unique, name: Swarmclaw.Registry},
      
      # Task Supervisor for isolated tool executions
      {Task.Supervisor, name: Swarmclaw.ToolSupervisor},

      # Database Repo connection pooler
      Swarmclaw.Repo,

      # Approval manager (session-scoped decisions + audit log)
      Swarmclaw.Tools.Approval,

      # Swarm coordinator for multi-agent fanout/cross-sharing
      Swarmclaw.SwarmCoordinator,

      # Memory Supervisor (E.g. SQLite connection pooling or ETS wrapper)
      {DynamicSupervisor, strategy: :one_for_one, name: Swarmclaw.MemorySupervisor},

      # Provider Supervisor (Manages LLM interaction pools or transient processes)
      {DynamicSupervisor, strategy: :one_for_one, name: Swarmclaw.ProviderSupervisor},

      # Channel Supervisor (Telegram / Discord websockets or bots)
      {DynamicSupervisor, strategy: :one_for_one, name: Swarmclaw.ChannelSupervisor},

      # Channel Manager — starts configured channel adapters under ChannelSupervisor
      Swarmclaw.Channel.Manager,

      # Agent DynamicSupervisor (Each agent is an isolated process holding state)
      {DynamicSupervisor, strategy: :one_for_one, name: Swarmclaw.AgentSupervisor},

      # Chronological Actions & Heartbeats
      {Swarmclaw.Autonomy.Heartbeat, []},

      # Cron Scheduler — recurring/one-shot agent-invokable jobs
      {Swarmclaw.Autonomy.Cron, []},

      # MCP protocol client — connects to configured MCP tool servers
      {Swarmclaw.Tools.MCP, []},

      # Agent Restorer — restores persisted agents from DB on startup
      {Swarmclaw.Agent.Restorer, []},

      # Gateway HTTP endpoints
      {Plug.Cowboy, scheme: :http, plug: Swarmclaw.Gateway.Endpoint, options: [port: gateway_port(), ip: gateway_ip()]}
    ]

    opts = [strategy: :one_for_all, name: Swarmclaw.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp gateway_port do
    Application.get_env(:swarmclaw, :gateway_port) ||
      ((System.get_env("PORT") || "4000") |> String.to_integer())
  end

  defp gateway_ip do
    Application.get_env(:swarmclaw, :gateway_ip, {127, 0, 0, 1})
  end
end
