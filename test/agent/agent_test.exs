defmodule Swarmclaw.AgentTest do
  use ExUnit.Case, async: true

  defmodule DummyProvider do
    @behaviour Swarmclaw.Provider

    @impl true
    def predict(_system_prompt, _history, options \\ []) do
      response =
        Keyword.get(
          options,
          :test_response,
          "This is a dummy response with <tool_call>{\"name\":\"shell\",\"arguments\":{\"command\":\"echo tool executed\"}}</tool_call> inside."
        )

      {:ok, response}
    end

    @impl true
    def predict_stream(_sys, _hist, _opts \\ []), do: []
  end
  
  alias Swarmclaw.Agent

  describe "agent lifecycle" do
    test "starts and registers an agent successfully" do
      agent_id = "test_agent_123"

      # Start an agent under the DynamicSupervisor
      {:ok, pid} = DynamicSupervisor.start_child(
        Swarmclaw.AgentSupervisor,
        {Swarmclaw.Agent, id: agent_id, system_prompt: "You are a test agent.", provider: DummyProvider}
      )

      assert is_pid(pid)
      
      # Verify registry lookup works
      assert [{registered_pid, _}] = Registry.lookup(Swarmclaw.Registry, {:agent, agent_id})
      assert registered_pid == pid

      # Get the initial state
      state = Agent.get_state(agent_id)
      assert state.id == agent_id
      assert state.history == []
    end

    test "handles user message cleanly" do
      agent_id = "test_agent_user_msg"
      
      DynamicSupervisor.start_child(
        Swarmclaw.AgentSupervisor,
        {Swarmclaw.Agent, id: agent_id, provider: DummyProvider}
      )

      # Send a message to the agent asynchronously
      :ok = Agent.send_message(agent_id, "Hello world")

      # Give GenServer time to process the cast
      :timer.sleep(100)

      # Look at the state to see if history updated
      state = Agent.get_state(agent_id)
      assert [{:user, "Hello world"} | _] = state.history
    end
  end
end
