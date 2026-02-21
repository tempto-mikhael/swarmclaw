defmodule Swarmclaw.Distributed.Cluster do
  @moduledoc """
  Handles native Erlang distribution clustering for multi-node deployments.
  By leveraging global registration or tools like `:pg` (Process Groups),
  Agents on Node A can seamlessly talk to Agents on Node B.
  """
  require Logger

  @doc """
  Connects this node to another node in the cluster.
  """
  def connect(node_name) do
    case Node.connect(node_name) do
      true ->
        Logger.info("Successfully connected to node #{node_name}")
        :global.sync()
        :ok
      
      false ->
        Logger.error("Failed to connect to node #{node_name}")
        {:error, :connection_failed}
      
      :ignored ->
        Logger.warning("Node connection ignored (node not alive)")
        {:error, :ignored}
    end
  end

  @doc """
  Finds an Agent process by ID across all connected nodes using Erlang's global registry
  or a distributed registry library like Horde.
  """
  def lookup_global_agent(agent_id) do
    # Placeholder for Horde or :global lookup
    # e.g., Horde.Registry.lookup(Swarmclaw.GlobalRegistry, agent_id)
    :global.whereis_name({:agent, agent_id})
  end
end
