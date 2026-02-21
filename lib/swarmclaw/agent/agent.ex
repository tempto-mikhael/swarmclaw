defmodule Swarmclaw.Agent do
  @moduledoc """
  Agent process representing a specific instance of an autonomous entity.
  Each Agent tracks its conversation history, internal state, rate limiting,
  and manages incoming communication strictly through message passing.
  """
  use GenServer
  require Logger

  # --- Client API ---

  @doc """
  Starts and supervises a new Agent process via DynamicSupervisor.
  """
  def start_link(opts) do
    agent_id = Keyword.fetch!(opts, :id)
    name = via_tuple(agent_id)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Send a message from the user or a channel to the agent.
  This triggers internal processing like provider requests.
  """
  def send_message(agent_id, message) do
    send_message(agent_id, message, "internal")
  end

  def send_message(agent_id, message, channel) do
    send_message(agent_id, message, channel, %{})
  end

  def send_message(agent_id, message, channel, context) when is_map(context) do
    GenServer.cast(via_tuple(agent_id), {:user_message, message, channel, context})
  end

  @doc """
  Ask for internal agent state (metadata, token count).
  """
  def get_state(agent_id) do
    GenServer.call(via_tuple(agent_id), :get_state)
  end

  defp via_tuple(agent_id) do
    {:via, Registry, {Swarmclaw.Registry, {:agent, agent_id}}}
  end

  # --- Server Callbacks ---

  @impl true
  def init(opts) do
    agent_id = Keyword.get(opts, :id)
    provider_mod = Keyword.get(opts, :provider, Swarmclaw.Provider.OpenAI)

    state = %{
      id: agent_id,
      history: Keyword.get(opts, :history, []),
      provider: provider_mod,
      provider_options: Keyword.get(opts, :provider_options, []),
      system_prompt: Keyword.get(opts, :system_prompt, "You are a helpful autonomous agent."),
      memory_ref: nil,
      token_budget: 10_000,
      last_channel: "internal",
      last_correlation_id: nil,
      active_tasks: %{} # Tracking async task refs to their intents (e.g. %{ref => :provider})
    }

    Logger.info("Agent #{agent_id} initialized.")
    Process.send_after(self(), :autonomy_tick, 5000)

    {:ok, state}
  end

  @impl true
  def handle_cast({:user_message, params, channel, context}, state) do
    correlation_id = Map.get(context, "correlation_id") || Map.get(context, :correlation_id)
    history = state.history ++ [{:user, params}]
    Logger.metadata(agent_id: state.id)
    Logger.info("Received user message. Interfacing with Provider.")

    :telemetry.execute(
      [:swarmclaw, :agent, :message_received],
      %{count: 1},
      %{agent_id: state.id, channel: channel, correlation_id: correlation_id}
    )

    task = Task.Supervisor.async_nolink(
      Swarmclaw.ToolSupervisor,
      fn -> state.provider.predict(state.system_prompt, history, state.provider_options) end
    )
    
    {:noreply,
     %{state |
       history: history,
       last_channel: channel,
       last_correlation_id: correlation_id,
       active_tasks: Map.put(state.active_tasks, task.ref, :provider)}}
  end

  @impl true
  def handle_call(:get_state, _from, state) do
    {:reply, state, state}
  end

  # --- Task Completions & Sub-Systems --- #

  # Provider finished generating response
  @impl true
  def handle_info({ref, {:ok, response}}, %{active_tasks: tasks} = state) when is_map_key(tasks, ref) do
    case Map.get(tasks, ref) do
      :provider ->
        tasks = Map.delete(tasks, ref)
        {assistant_text, tool_calls} = Swarmclaw.Agent.Parser.parse_response(response)

        history =
          if assistant_text == "" do
            state.history
          else
            state.history ++ [{:assistant, assistant_text}]
          end

        Logger.info("Provider generated response. Parsed #{length(tool_calls)} tool calls.")

        new_tasks = Enum.reduce(tool_calls, tasks, fn %{tool: tool_name, payload: payload, tool_call_id: tool_call_id}, acc ->
          Logger.debug("Found tool call: #{tool_name} with payload #{inspect(payload)}")
          t =
            Swarmclaw.Tools.Executor.execute(tool_name, payload,
              channel: state.last_channel,
              correlation_id: state.last_correlation_id
            )

          Map.put(acc, t.ref, {:tool, tool_name, tool_call_id})
        end)

        # When there are no tool calls the LLM response is final — send it back to the originating channel
        if tool_calls == [] and assistant_text != "" do
          chat_id = state.last_correlation_id || ""
          channel = state.last_channel || "internal"
          if channel != "internal" and chat_id != "" do
            Swarmclaw.Channel.Router.send(channel, chat_id, assistant_text)
          end
        end

        # Persist conversation history to DB (async, non-blocking)
        Task.start(fn -> Swarmclaw.Agent.Store.save_history(state.id, history) end)

        {:noreply, %{state | history: history, active_tasks: new_tasks}}

      _ ->
        {:noreply, state}
    end
  end

  # Tool execution finished
  @impl true
  def handle_info({ref, {:ok, tool_result}}, %{active_tasks: tasks} = state) when is_map_key(tasks, ref) do
    {:tool, tool_name, tool_call_id} = Map.get(tasks, ref)
    tasks = Map.delete(tasks, ref)
    Logger.info("Tool #{tool_name} completed cleanly. Preparing next provider step.")

    history = state.history ++ [{:user, format_tool_result(tool_name, tool_result, "ok", tool_call_id)}]

    # Re-trigger Provider immediately to let the LLM evaluate the tool output
    task = Task.Supervisor.async_nolink(
      Swarmclaw.ToolSupervisor,
      fn -> state.provider.predict(state.system_prompt, history, state.provider_options) end
    )
    
    {:noreply, %{state | history: history, active_tasks: Map.put(tasks, task.ref, :provider)}}
  end

  @impl true
  def handle_info({ref, {:error, reason}}, %{active_tasks: tasks} = state) when is_map_key(tasks, ref) do
    intent = Map.get(tasks, ref)
    Logger.error("A task #{inspect(intent)} produced an explicit error: #{inspect(reason)}")

    case intent do
      {:tool, tool_name, tool_call_id} ->
        next_tasks = Map.delete(tasks, ref)
        history = state.history ++ [{:user, format_tool_result(tool_name, inspect(reason), "error", tool_call_id)}]

        task = Task.Supervisor.async_nolink(
          Swarmclaw.ToolSupervisor,
          fn -> state.provider.predict(state.system_prompt, history, state.provider_options) end
        )

        {:noreply, %{state | history: history, active_tasks: Map.put(next_tasks, task.ref, :provider)}}

      _ ->
        {:noreply, %{state | active_tasks: Map.delete(tasks, ref)}}
    end
  end

  # Task failure (Tool or Provider crashed)
  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{active_tasks: tasks} = state) do
    if Map.has_key?(tasks, ref) do
      if reason == :normal do
        {:noreply, state}
      else
        Logger.error("A supervised task failed: #{inspect(reason)}. Agent remains alive.")
        {:noreply, %{state | active_tasks: Map.delete(tasks, ref)}}
      end
    else
      {:noreply, state}
    end
  end

  # Autonomy Tick
  @impl true
  def handle_info(:autonomy_tick, state) do
    # Perform background autonomy operations (memory hygiene, checking goals)
    Process.send_after(self(), :autonomy_tick, 30_000)
    {:noreply, state}
  end

  defp format_tool_result(tool_name, content, status, nil) do
    "[Tool results]\n<tool_result name=\"#{tool_name}\" status=\"#{status}\">\n#{content}\n</tool_result>"
  end

  defp format_tool_result(tool_name, content, status, tool_call_id) do
    "[Tool results]\n<tool_result id=\"#{tool_call_id}\" name=\"#{tool_name}\" status=\"#{status}\">\n#{content}\n</tool_result>"
  end

end
