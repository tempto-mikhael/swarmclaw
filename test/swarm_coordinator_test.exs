defmodule Swarmclaw.SwarmCoordinatorTest do
  use ExUnit.Case, async: false

  alias Swarmclaw.SwarmCoordinator

  defmodule TestProvider do
    @behaviour Swarmclaw.Provider

    @impl true
    def predict(_system_prompt, history, _opts \\ []) do
      latest_user =
        history
        |> Enum.reverse()
        |> Enum.find_value("", fn
          {:user, msg} when is_binary(msg) -> msg
          _ -> nil
        end)

      {:ok, "handled: " <> latest_user}
    end

    @impl true
    def predict_stream(_system_prompt, _history, _opts \\ []), do: []
  end

  test "runs multi-agent task and records results" do
    ids = ["swarm-a", "swarm-b", "swarm-c"]

    for id <- ids do
      {:ok, _pid} =
        DynamicSupervisor.start_child(
          Swarmclaw.AgentSupervisor,
          {Swarmclaw.Agent, id: id, provider: TestProvider}
        )
    end

    assert {:ok, run_id} =
             SwarmCoordinator.run(ids, "investigate alpha", collect_after_ms: 500, share_results: false)

    Process.sleep(1_200)

    assert {:ok, run} = SwarmCoordinator.status(run_id)
    assert run.status == :completed
    assert Map.keys(run.agent_states) |> Enum.sort() == Enum.sort(ids)
    assert Enum.any?(run.agent_states, fn {_id, state} -> state == :completed end)

    events = SwarmCoordinator.events_since(0, 100)
    assert Enum.any?(events, fn event -> event.type == :run_started and event.payload.run_id == run_id end)
    assert Enum.any?(events, fn event -> event.type == :run_completed and event.payload.run_id == run_id end)
  end

  test "cross-shares peer context when enabled" do
    ids = ["swarm-p1", "swarm-p2", "swarm-p3"]

    for id <- ids do
      {:ok, _pid} =
        DynamicSupervisor.start_child(
          Swarmclaw.AgentSupervisor,
          {Swarmclaw.Agent, id: id, provider: TestProvider}
        )
    end

    assert {:ok, _run_id} =
             SwarmCoordinator.run(ids, "peer-collab", collect_after_ms: 300, share_results: true)

    Process.sleep(1000)

    for id <- ids do
      state = Swarmclaw.Agent.get_state(id)

      assert Enum.any?(state.history, fn
               {:user, content} when is_binary(content) ->
                 String.contains?(content, "[Swarm peer context]")

               _ ->
                 false
             end)
    end
  end
end
