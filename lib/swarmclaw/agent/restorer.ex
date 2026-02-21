defmodule Swarmclaw.Agent.Restorer do
  @moduledoc """
  Restores persisted agents from the database on application startup.
  Runs as a Task that executes after the supervision tree is up.
  """
  use Task, restart: :transient
  require Logger

  def start_link(_opts) do
    Task.start_link(__MODULE__, :restore, [])
  end

  def restore do
    # Small delay to ensure all supervisors are ready
    Process.sleep(500)

    agents = Swarmclaw.Agent.Store.list_active()

    if agents == [] do
      Logger.info("[Restorer] No persisted agents to restore.")
    else
      Logger.info("[Restorer] Restoring #{length(agents)} persisted agent(s)...")

      Enum.each(agents, fn agent ->
        provider_options =
          if agent.model, do: [model: agent.model], else: []

        case DynamicSupervisor.start_child(
               Swarmclaw.AgentSupervisor,
               {Swarmclaw.Agent,
                id: agent.id,
                provider: agent.provider_mod,
                system_prompt: agent.system_prompt,
                provider_options: provider_options,
                history: agent.history}
             ) do
          {:ok, _pid} ->
            Logger.info("[Restorer] Agent '#{agent.id}' restored (#{length(agent.history)} messages).")

          {:error, {:already_started, _}} ->
            Logger.info("[Restorer] Agent '#{agent.id}' already running, skipped.")

          {:error, reason} ->
            Logger.error("[Restorer] Failed to restore agent '#{agent.id}': #{inspect(reason)}")
        end
      end)
    end
  end
end
