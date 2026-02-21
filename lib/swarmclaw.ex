defmodule Swarmclaw do
  @moduledoc """
  The top-level interface for passing messages and interacting with the 
  `swarmclaw` autonomous agent organism.

  Functions here provide thin wrappers over the isolated subsystems 
  (like Gateway, Agent processes, Memory) allowing external elixir
  applications to use this as a library.
  """

  @doc """
  Interact directly with an agent. Spawns it if it's not supervised.
  """
  def send_command(agent_id, command) do
    # Verify if it's registered
    case Registry.lookup(Swarmclaw.Registry, {:agent, agent_id}) do
      [{pid, _}] ->
        Swarmclaw.Agent.send_message(pid, command)
        :ok
      
      [] ->
        # Spin it up on demand through the supervisor
        {:ok, pid} = DynamicSupervisor.start_child(
          Swarmclaw.AgentSupervisor,
          {Swarmclaw.Agent, id: agent_id}
        )
        Swarmclaw.Agent.send_message(pid, command)
        :ok
    end
  end

  @doc """
  Connect this node to the rest of the zeroclaw cluster.
  """
  defdelegate connect(node_name), to: Swarmclaw.Distributed.Cluster
end
