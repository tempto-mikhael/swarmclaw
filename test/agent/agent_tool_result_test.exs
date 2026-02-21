defmodule Swarmclaw.AgentToolResultTest do
  use ExUnit.Case, async: false

  alias Swarmclaw.Agent
  alias Swarmclaw.Tools.Approval

  setup do
    original = Application.get_env(:swarmclaw, Approval)

    on_exit(fn ->
      Application.put_env(:swarmclaw, Approval, original)
      :ok = Approval.reset_session()
    end)

    Application.put_env(:swarmclaw, Approval,
      mode: :full,
      auto_approve: [],
      always_ask: [],
      prompt_module: Approval.PromptAutoYes,
      channel_rules: %{}
    )

    :ok = Approval.reset_session()
    :ok
  end

  defmodule WithToolCallIdProvider do
    @behaviour Swarmclaw.Provider

    @impl true
    def predict(_system_prompt, history, _options \\ []) do
      if Enum.any?(history, fn
           {:user, content} when is_binary(content) -> String.contains?(content, "<tool_result")
           _ -> false
         end) do
        {:ok, "Done"}
      else
        {:ok,
         %{
           "text" => "",
           "tool_calls" => [
              %{"name" => "non_existent_tool", "id" => "tc_flow_1", "arguments" => %{}}
           ]
         }}
      end
    end

    @impl true
    def predict_stream(_sys, _hist, _opts \\ []), do: []
  end

  test "tool result contains id attribute when tool_call_id exists" do
    agent_id = "tool_result_id_agent"

    {:ok, _pid} =
      DynamicSupervisor.start_child(
        Swarmclaw.AgentSupervisor,
        {Agent, id: agent_id, provider: WithToolCallIdProvider}
      )

    :ok = Agent.send_message(agent_id, "start")
    case wait_for_tool_result(agent_id, "tc_flow_1", 100) do
      {:ok, _state} ->
        assert true

      {:error, state} ->
        flunk("Expected tool_result with id tc_flow_1. Final history: #{inspect(state.history)}")
    end
  end

  defp wait_for_tool_result(agent_id, _tool_call_id, 0), do: {:error, Agent.get_state(agent_id)}

  defp wait_for_tool_result(agent_id, tool_call_id, attempts_left) do
    state = Agent.get_state(agent_id)

    found? =
      Enum.any?(state.history, fn
        {:user, message} when is_binary(message) ->
          String.contains?(message, "<tool_result id=\"#{tool_call_id}\"")

        _ ->
          false
      end)

    if found? do
      {:ok, state}
    else
      :timer.sleep(100)
      wait_for_tool_result(agent_id, tool_call_id, attempts_left - 1)
    end
  end
end