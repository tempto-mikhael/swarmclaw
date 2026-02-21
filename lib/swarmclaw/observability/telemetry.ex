defmodule Swarmclaw.Observability.Telemetry do
  @moduledoc """
  Integration with `:telemetry` and standard structured logging.
  Every subsystem logs spans here.
  """
  require Logger

  def setup do
    Logger.info("Attaching Telemetry Handlers")
    
    events = [
      [:swarmclaw, :agent, :message_received],
      [:swarmclaw, :provider, :stop],
      [:swarmclaw, :tool, :execution_failed],
      [:swarmclaw, :approval, :decision],
      [:swarmclaw, :tool, :execution_completed],
      [:swarmclaw, :tool, :execution_blocked]
    ]

    case :telemetry.attach_many(
      "swarmclaw-handler",
      events,
      &__MODULE__.handle_event/4,
      nil
    ) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
      {:error, reason} -> Logger.warning("Telemetry attach failed: #{inspect(reason)}")
    end
  end

  def handle_event([:swarmclaw, :agent, :message_received], measurements, metadata, _config) do
    Logger.info("[Telemetry] Agent #{metadata.agent_id} received message.", 
        measurements: measurements)
  end

  def handle_event([:swarmclaw, :provider, :stop], measurements, metadata, _config) do
    duration_ms = System.convert_time_unit(measurements.duration, :native, :millisecond)
    Logger.info("[Telemetry] Provider request finished in #{duration_ms}ms", metadata: metadata)
  end

  def handle_event([:swarmclaw, :tool, :execution_failed], _measurements, metadata, _config) do
    Logger.error("[Telemetry] Tool execution crash: #{metadata.tool_name}")
  end

  def handle_event([:swarmclaw, :approval, :decision], _measurements, metadata, _config) do
    Logger.info(
      "[Telemetry] Approval decision for #{metadata.tool_name}: #{metadata.decision} (#{metadata.channel}/#{metadata.mode})"
    )
  end

  def handle_event([:swarmclaw, :tool, :execution_completed], _measurements, metadata, _config) do
    Logger.info(
      "[Telemetry] Tool #{metadata.tool_name} completed with status=#{metadata.status} on #{metadata.channel}"
    )
  end

  def handle_event([:swarmclaw, :tool, :execution_blocked], _measurements, metadata, _config) do
    Logger.warning(
      "[Telemetry] Tool #{metadata.tool_name} blocked on #{metadata.channel} by #{metadata.reason}"
    )
  end
end
