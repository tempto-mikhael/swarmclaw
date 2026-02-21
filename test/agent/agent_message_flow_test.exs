defmodule Swarmclaw.AgentMessageFlowTest do
  use ExUnit.Case, async: true

  alias Swarmclaw.Agent

  defmodule NoToolProvider do
    @behaviour Swarmclaw.Provider

    @impl true
    def predict(_system_prompt, _history, _options \\ []) do
      {:ok, "Planning response with no tool call."}
    end

    @impl true
    def predict_stream(_sys, _hist, _opts \\ []), do: []
  end

  test "agent stores plain assistant text when provider returns no tool call" do
    agent_id = "msg_flow_agent"

    {:ok, _pid} =
      DynamicSupervisor.start_child(
        Swarmclaw.AgentSupervisor,
        {Agent, id: agent_id, provider: NoToolProvider}
      )

    :ok = Agent.send_message(agent_id, "hello")
    :timer.sleep(150)

    state = Agent.get_state(agent_id)

    assert Enum.member?(state.history, {:user, "hello"})
    assert Enum.member?(state.history, {:assistant, "Planning response with no tool call."})
  end
end
