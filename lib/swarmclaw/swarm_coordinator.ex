defmodule Swarmclaw.SwarmCoordinator do
  @moduledoc """
  Coordinates fan-out tasks across multiple agents and optionally cross-shares
  each agent's result as context to peers.
  """

  use GenServer

  @default_collect_after_ms 1_500
  @max_events 300

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def run(agent_ids, prompt, opts \\ []) when is_list(agent_ids) and is_binary(prompt) do
    GenServer.call(__MODULE__, {:run, agent_ids, prompt, opts}, 15_000)
  end

  def status(run_id) when is_binary(run_id) do
    GenServer.call(__MODULE__, {:status, run_id})
  end

  def list_runs(limit \\ 20) do
    GenServer.call(__MODULE__, {:list_runs, limit})
  end

  def events_since(sequence \\ 0, limit \\ 100) do
    GenServer.call(__MODULE__, {:events_since, sequence, limit})
  end

  @impl true
  def init(_opts) do
    {:ok, %{runs: %{}, events: [], sequence: 0}}
  end

  @impl true
  def handle_call({:run, agent_ids, prompt, opts}, _from, state) do
    ids =
      agent_ids
      |> Enum.map(&to_string/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    if ids == [] do
      {:reply, {:error, :no_agents}, state}
    else
      collect_after_ms = Keyword.get(opts, :collect_after_ms, @default_collect_after_ms)
      share_results = Keyword.get(opts, :share_results, true)
      context_items = Keyword.get(opts, :contexts, [])
      {prompt_with_context, context_meta} = Swarmclaw.Swarm.Context.compose(prompt, context_items)
      run_id = "swarm-" <> Integer.to_string(System.unique_integer([:positive]))

      for agent_id <- ids do
        ensure_agent(agent_id, opts)

        Swarmclaw.Agent.send_message(agent_id, prompt_with_context, "internal", %{
          correlation_id: run_id,
          swarm_run_id: run_id
        })
      end

      run = %{
        id: run_id,
        status: :running,
        prompt: prompt,
        context_meta: context_meta,
        agent_ids: ids,
        agent_states: Map.new(ids, &{&1, :running}),
        share_results: share_results,
        started_at: DateTime.utc_now(),
        completed_at: nil,
        results: %{}
      }

      Process.send_after(self(), {:collect_results, run_id}, collect_after_ms)

      state =
        state
        |> put_in([:runs, run_id], run)
        |> put_event(:run_started, %{
          run_id: run_id,
          agent_ids: ids,
          prompt: prompt,
          context_meta: context_meta
        })

      {:reply, {:ok, run_id}, state}
    end
  end

  def handle_call({:status, run_id}, _from, state) do
    case Map.get(state.runs, run_id) do
      nil -> {:reply, {:error, :not_found}, state}
      run -> {:reply, {:ok, run}, state}
    end
  end

  def handle_call({:list_runs, limit}, _from, state) do
    safe_limit =
      case limit do
        n when is_integer(n) and n > 0 and n <= 200 -> n
        _ -> 20
      end

    runs =
      state.runs
      |> Map.values()
      |> Enum.sort_by(& &1.started_at, {:desc, DateTime})
      |> Enum.take(safe_limit)

    {:reply, runs, state}
  end

  def handle_call({:events_since, sequence, limit}, _from, state) do
    safe_limit =
      case limit do
        n when is_integer(n) and n > 0 and n <= 500 -> n
        _ -> 100
      end

    events =
      state.events
      |> Enum.filter(fn event -> event.sequence > sequence end)
      |> Enum.take(safe_limit)

    {:reply, events, state}
  end

  @impl true
  def handle_info({:collect_results, run_id}, state) do
    case Map.get(state.runs, run_id) do
      nil ->
        {:noreply, state}

      run ->
        result_entries =
          Enum.reduce(run.agent_ids, %{}, fn agent_id, acc ->
            Map.put(acc, agent_id, extract_latest_assistant(agent_id))
          end)

        results =
          Enum.map(result_entries, fn {agent_id, {:ok, content}} -> {agent_id, content} end)
          |> Enum.into(%{})

        agent_states =
          Enum.map(result_entries, fn
            {agent_id, {:ok, _}} -> {agent_id, :completed}
            {agent_id, {:error, _}} -> {agent_id, :error}
          end)
          |> Enum.into(%{})

        state =
          Enum.reduce(result_entries, state, fn
            {agent_id, {:ok, _}}, acc ->
              put_event(acc, :agent_completed, %{run_id: run_id, agent_id: agent_id, status: :completed})

            {agent_id, {:error, reason}}, acc ->
              put_event(acc, :agent_completed, %{run_id: run_id, agent_id: agent_id, status: :error, reason: reason})
          end)

        if run.share_results do
          for agent_id <- run.agent_ids do
            peer_context =
              results
              |> Enum.reject(fn {peer_id, _} -> peer_id == agent_id end)
              |> Enum.map_join("\n\n", fn {peer_id, content} ->
                "Peer result from #{peer_id}:\n#{content}"
              end)

            if String.trim(peer_context) != "" do
              Swarmclaw.Agent.send_message(
                agent_id,
                "[Swarm peer context]\n" <> peer_context,
                "internal",
                %{correlation_id: run_id, swarm_run_id: run_id, source: "swarm_coordinator"}
              )
            end
          end
        end

        updated_run =
          run
          |> Map.put(:status, :completed)
          |> Map.put(:completed_at, DateTime.utc_now())
          |> Map.put(:agent_states, agent_states)
          |> Map.put(:results, results)

        state =
          state
          |> put_in([:runs, run_id], updated_run)
          |> put_event(:run_completed, %{run_id: run_id, status: :completed, agent_states: agent_states})

        {:noreply, state}
    end
  end

  defp ensure_agent(agent_id, opts) do
    case Registry.lookup(Swarmclaw.Registry, {:agent, agent_id}) do
      [{_pid, _}] ->
        :ok

      [] ->
        provider = Keyword.get(opts, :provider, Swarmclaw.SwarmCoordinator.LocalProvider)
        provider_options = Keyword.get(opts, :provider_options, [])

        case DynamicSupervisor.start_child(
               Swarmclaw.AgentSupervisor,
               {Swarmclaw.Agent,
                id: agent_id, provider: provider, provider_options: provider_options}
             ) do
          {:ok, _pid} -> :ok
          {:error, {:already_started, _pid}} -> :ok
          _ -> :ok
        end
    end
  end

  defp extract_latest_assistant(agent_id) do
    case Swarmclaw.Agent.get_state(agent_id) do
      %{history: history} when is_list(history) ->
        case Enum.find_value(Enum.reverse(history), nil, fn
               {:assistant, content} when is_binary(content) and content != "" -> content
               _ -> nil
             end) do
          nil -> {:error, "empty assistant output"}
          content -> {:ok, content}
        end

      _ ->
        {:error, "agent state unavailable"}
    end
  rescue
    _ -> {:error, "agent crashed or unavailable"}
  end

  defp put_event(state, type, payload) do
    sequence = state.sequence + 1

    event = %{
      sequence: sequence,
      type: type,
      payload: payload,
      timestamp: DateTime.utc_now()
    }

    events =
      (state.events ++ [event])
      |> trim_events()

    %{state | sequence: sequence, events: events}
  end

  defp trim_events(events) do
    if length(events) > @max_events do
      Enum.take(events, -@max_events)
    else
      events
    end
  end

  defmodule LocalProvider do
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

      {:ok, "swarm-local: " <> latest_user}
    end

    @impl true
    def predict_stream(_system_prompt, _history, _opts \\ []), do: []
  end
end
