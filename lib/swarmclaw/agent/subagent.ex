defmodule Swarmclaw.Agent.Subagent do
  @moduledoc """
  Spawns ephemeral subagents that run a single task, report back, and terminate.

  A subagent is an isolated agent process with:
  - Its own conversation history (starts from a task prompt)
  - Access to a restricted tool set (file_read, file_write, file_list, web_search, web_fetch — NO spawn/shell)
  - A maximum iteration cap (prevents runaway loops)
  - Result announced back to the parent agent via `Agent.send_message/4`

  Usage from the executor:
      Swarmclaw.Agent.Subagent.spawn("Summarise the README", label: "readme-summary")
  """
  require Logger

  @max_iterations 15
  @subagent_tools ~w(file_read file_write file_list web_search web_fetch memory_store memory_recall request)

  @doc """
  Spawn a background subagent. Returns {:ok, subagent_id} immediately.

  Options:
  - `:label` — short display name (default: "subagent")
  - `:parent_agent` — agent_id to announce results to (default: "default")
  - `:provider` — provider module (default: agent's provider)
  - `:provider_options` — LLM options (default: [])
  """
  def spawn(task, opts \\ []) when is_binary(task) do
    label         = Keyword.get(opts, :label, "subagent")
    parent_agent  = Keyword.get(opts, :parent_agent, "default")
    provider      = Keyword.get(opts, :provider, Swarmclaw.Provider.OpenAI)
    provider_opts = Keyword.get(opts, :provider_options, [])

    sub_id = generate_id()

    Task.Supervisor.start_child(Swarmclaw.ToolSupervisor, fn ->
      Logger.metadata(agent_id: "sub:#{sub_id}")
      Logger.info("[Subagent #{sub_id}] spawned — #{label}: #{String.slice(task, 0, 120)}")

      result = run_loop(sub_id, task, provider, provider_opts, @max_iterations)

      # Announce result back to parent
      announce(parent_agent, sub_id, label, task, result)
    end)

    {:ok, sub_id}
  end

  @doc "List tool names available to subagents."
  def allowed_tools, do: @subagent_tools

  # ---- Internal Loop -------------------------------------------------------

  defp run_loop(sub_id, task, provider, provider_opts, max_iters) do
    system_prompt = build_system_prompt(task)
    history = [{:user, task}]

    iterate(sub_id, system_prompt, history, provider, provider_opts, 0, max_iters)
  end

  defp iterate(_sub_id, _sys, history, _provider, _opts, iter, max) when iter >= max do
    # Extract last assistant message as the result
    last_assistant(history) || "(subagent reached iteration limit without a final answer)"
  end

  defp iterate(sub_id, sys, history, provider, opts, iter, max) do
    case provider.predict(sys, history, opts) do
      {:ok, response} ->
        {text, tool_calls} = Swarmclaw.Agent.Parser.parse_response(response)

        history =
          if text != "" do
            history ++ [{:assistant, text}]
          else
            history
          end

        if tool_calls == [] do
          # No more tool calls — we're done
          text
        else
          # Execute tools synchronously (subagent is already in a Task)
          history =
            Enum.reduce(tool_calls, history, fn %{tool: tool_name, payload: payload, tool_call_id: tcid}, h ->
              result =
                if tool_name in @subagent_tools do
                  execute_tool_sync(tool_name, payload)
                else
                  {:error, "Tool #{tool_name} not available to subagents"}
                end

              {status, body} =
                case result do
                  {:ok, body}    -> {"ok", body}
                  {:error, body} -> {"error", body}
                end

              h ++ [{:user, format_tool_result(tool_name, body, status, tcid)}]
            end)

          iterate(sub_id, sys, history, provider, opts, iter + 1, max)
        end

      {:error, reason} ->
        Logger.error("[Subagent #{sub_id}] provider error at iter #{iter}: #{inspect(reason)}")
        "(subagent provider error: #{inspect(reason)})"
    end
  end

  # ---- Helpers -------------------------------------------------------------

  defp execute_tool_sync(tool_name, payload) do
    # Run in the same process — subagent is already supervised
    task = Swarmclaw.Tools.Executor.execute(tool_name, payload)

    case Task.await(task, 30_000) do
      {:ok, result}    -> {:ok, result}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, "Tool execution error: #{Exception.message(e)}"}
  end

  defp announce(parent_agent, sub_id, label, task, result) do
    summary = """
    [Subagent completed]
    ID: #{sub_id}
    Label: #{label}
    Task: #{String.slice(task, 0, 200)}
    Result: #{String.slice(to_string(result), 0, 4000)}
    """

    Swarmclaw.Agent.send_message(parent_agent, summary, "system", %{
      "correlation_id" => "subagent:#{sub_id}",
      "subagent_id" => sub_id
    })
  rescue
    e ->
      Logger.error("[Subagent #{sub_id}] failed to announce: #{Exception.message(e)}")
  end

  defp build_system_prompt(task) do
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    """
    You are a focused subagent. Current time: #{now}.

    Your task:
    #{task}

    Rules:
    - Complete the task and provide a clear, concise result.
    - You have access to: file_read, file_write, file_list, web_search, web_fetch, memory, request tools.
    - Do NOT attempt to spawn other subagents.
    - Stay focused — do not pursue side tasks.
    - When done, provide your final answer as a plain text response with no tool calls.
    """
  end

  defp last_assistant(history) do
    history
    |> Enum.reverse()
    |> Enum.find_value(fn
      {:assistant, text} when text != "" -> text
      _ -> nil
    end)
  end

  defp format_tool_result(tool_name, content, status, nil) do
    "[Tool results]\n<tool_result name=\"#{tool_name}\" status=\"#{status}\">\n#{content}\n</tool_result>"
  end

  defp format_tool_result(tool_name, content, status, tool_call_id) do
    "[Tool results]\n<tool_result id=\"#{tool_call_id}\" name=\"#{tool_name}\" status=\"#{status}\">\n#{content}\n</tool_result>"
  end

  defp generate_id do
    :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
  end
end
