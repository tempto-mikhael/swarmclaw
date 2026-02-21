defmodule Swarmclaw.Tools.Approval do
  @moduledoc """
  Session-scoped approval manager for tool execution.

  Supports supervised/full/read_only modes, optional prompt hooks,
  session "always allow" decisions, and audit logging.
  """

  use GenServer
  import Ecto.Query

  alias Swarmclaw.Repo
  alias Swarmclaw.Tools.ApprovalLog

  @app :swarmclaw
  @config_key __MODULE__

  @type decision :: :yes | :no | :always

  defmodule Prompt do
    @callback decide(tool_name :: String.t(), payload :: map(), channel :: String.t()) ::
                Swarmclaw.Tools.Approval.decision()
  end

  defmodule PromptAutoYes do
    @behaviour Prompt

    @impl true
    def decide(_tool_name, _payload, _channel), do: :yes
  end

  defmodule PromptCLI do
    @behaviour Prompt

    @app :swarmclaw
    @approval_key Swarmclaw.Tools.Approval

    @impl true
    def decide(tool_name, payload, channel) do
      if channel == "cli" do
        summary = summarize_payload(payload)
        IO.puts("")
        IO.puts("🔧 Agent wants to execute: #{tool_name}")
        IO.puts("   #{summary}")

        input_fun = prompt_input_fun()
        response = input_fun.("   [Y]es / [N]o / [A]lways for #{tool_name}: ")
        parse_input(response)
      else
        :yes
      end
    end

    @spec parse_input(String.t() | nil) :: Swarmclaw.Tools.Approval.decision()
    def parse_input(input) when is_binary(input) do
      case input |> String.trim() |> String.downcase() do
        "y" -> :yes
        "yes" -> :yes
        "a" -> :always
        "always" -> :always
        _ -> :no
      end
    end

    def parse_input(_), do: :no

    defp summarize_payload(payload) when is_map(payload) do
      payload
      |> Enum.map(fn {k, v} -> "#{k}: #{truncate(v)}" end)
      |> Enum.join(", ")
    end

    defp summarize_payload(payload), do: truncate(payload)

    defp truncate(value) when is_map(value) do
      inspect(value) |> String.slice(0, 120)
    end

    defp truncate(value) when is_list(value) do
      inspect(value) |> String.slice(0, 120)
    end

    defp truncate(value) do
      value
      |> to_string()
      |> String.trim()
      |> String.slice(0, 120)
    end

    defp prompt_input_fun do
      Process.get(:approval_prompt_input_fun) ||
        (Application.get_env(@app, @approval_key, [])
         |> Keyword.get(:prompt_input_fun, &IO.gets/1))
    end
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec approve(String.t(), map(), String.t(), Keyword.t()) :: :ok | {:error, :denied}
  def approve(tool_name, payload) do
    approve(tool_name, payload, "internal", [])
  end

  def approve(tool_name, payload, channel) do
    approve(tool_name, payload, channel, [])
  end

  def approve(tool_name, payload, channel, opts) when is_list(opts) do
    correlation_id = Keyword.get(opts, :correlation_id)
    GenServer.call(__MODULE__, {:approve, tool_name, payload, channel, correlation_id})
  end

  def audit_log do
    GenServer.call(__MODULE__, :audit_log)
  end

  def persisted_audit_log(limit \\ 100) do
    ApprovalLog
    |> order_by([entry], desc: entry.inserted_at)
    |> limit(^limit)
    |> Repo.all()
    |> Enum.map(fn row ->
      %{
        timestamp: row.inserted_at,
        tool_name: row.tool_name,
        arguments_summary: row.arguments_summary,
        arguments: row.arguments,
        decision: normalize_decision(row.decision),
        channel: row.channel,
        correlation_id: row.correlation_id
      }
    end)
  end

  def session_allowlist do
    GenServer.call(__MODULE__, :session_allowlist)
  end

  def reset_session do
    GenServer.call(__MODULE__, :reset_session)
  end

  @impl true
  def init(_opts) do
    {:ok, %{allowlist: MapSet.new(), audit_log: []}}
  end

  @impl true
  def handle_call({:approve, tool_name, payload, channel, correlation_id}, _from, state) do
    config = channel_config(channel)
    mode = Keyword.get(config, :mode, :supervised)
    decision = evaluate_decision(tool_name, payload, channel, state.allowlist, config)
    next_state = apply_decision(state, tool_name, payload, channel, correlation_id, decision)

    :telemetry.execute(
      [:swarmclaw, :approval, :decision],
      %{count: 1},
      %{tool_name: tool_name, decision: decision, channel: channel, mode: mode, correlation_id: correlation_id}
    )

    result =
      case decision do
        :yes -> :ok
        :always -> :ok
        :no -> {:error, :denied}
      end

    {:reply, result, next_state}
  end

  @impl true
  def handle_call(:audit_log, _from, state), do: {:reply, Enum.reverse(state.audit_log), state}

  @impl true
  def handle_call(:session_allowlist, _from, state), do: {:reply, state.allowlist, state}

  @impl true
  def handle_call(:reset_session, _from, _state), do: {:reply, :ok, %{allowlist: MapSet.new(), audit_log: []}}

  defp evaluate_decision(tool_name, payload, channel, allowlist, config) do
    mode = Keyword.get(config, :mode, :supervised)
    auto_approve = MapSet.new(Keyword.get(config, :auto_approve, []))
    always_ask = MapSet.new(Keyword.get(config, :always_ask, []))

    cond do
      mode == :full ->
        :yes

      mode == :read_only ->
        :no

      MapSet.member?(always_ask, tool_name) ->
        prompt_decision(config, tool_name, payload, channel)

      MapSet.member?(auto_approve, tool_name) ->
        :yes

      MapSet.member?(allowlist, tool_name) ->
        :yes

      mode == :supervised ->
        prompt_decision(config, tool_name, payload, channel)

      true ->
        :yes
    end
  end

  defp prompt_decision(config, tool_name, payload, channel) do
    prompt_module = Keyword.get(config, :prompt_module, PromptAutoYes)
    prompt_input_fun = Keyword.get(config, :prompt_input_fun)

    if prompt_input_fun do
      Process.put(:approval_prompt_input_fun, prompt_input_fun)
    end

    try do
      case prompt_module.decide(tool_name, payload, channel) do
        :yes -> :yes
        :always -> :always
        _ -> :no
      end
    after
      if prompt_input_fun, do: Process.delete(:approval_prompt_input_fun)
    end
  end

  defp channel_config(channel) do
    base = Application.get_env(@app, @config_key, [])
    channel_rules = Keyword.get(base, :channel_rules, %{})

    overrides =
      Enum.find_value(channel_rules, [], fn
        {key, value} when key == channel -> value
        {key, value} when is_atom(key) ->
          if Atom.to_string(key) == channel, do: value, else: nil

        _ -> nil
      end)

    Keyword.merge(base, overrides)
  end

  defp apply_decision(state, tool_name, payload, channel, correlation_id, decision) do
    allowlist =
      if decision == :always do
        MapSet.put(state.allowlist, tool_name)
      else
        state.allowlist
      end

    sanitized_payload = redact_sensitive_keys(payload)

    entry = %{
      timestamp: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      tool_name: tool_name,
      arguments_summary: summarize(sanitized_payload),
      arguments: sanitized_payload,
      decision: decision,
      channel: channel,
      correlation_id: correlation_id
    }

    persist_entry(entry)

    %{state | allowlist: allowlist, audit_log: [entry | state.audit_log]}
  end

  defp persist_entry(entry) do
    attrs = %{
      tool_name: entry.tool_name,
      arguments_summary: entry.arguments_summary,
      arguments: entry.arguments,
      decision: Atom.to_string(entry.decision),
      channel: entry.channel,
      correlation_id: entry.correlation_id
    }

    %ApprovalLog{}
    |> ApprovalLog.changeset(attrs)
    |> Repo.insert()

    :ok
  rescue
    _ -> :ok
  end

  defp normalize_decision("yes"), do: :yes
  defp normalize_decision("always"), do: :always
  defp normalize_decision("no"), do: :no
  defp normalize_decision(_), do: :no

  defp summarize(payload) when is_map(payload) do
    payload
    |> Enum.map(fn {k, v} -> "#{k}: #{truncate(v)}" end)
    |> Enum.join(", ")
  end

  defp summarize(payload), do: truncate(payload)

  defp truncate(value) when is_map(value) do
    inspect(value) |> String.slice(0, 120)
  end

  defp truncate(value) when is_list(value) do
    inspect(value) |> String.slice(0, 120)
  end

  defp truncate(value) do
    value
    |> to_string()
    |> String.trim()
    |> String.slice(0, 120)
  end

  # ---- Sensitive Field Redaction -------------------------------------------

  @sensitive_keys ~w(
    api_key password secret token access_token bot_token signing_secret
    app_secret verification_token credentials private_key auth_token
    bearer authorization x-api-key x-subscription-token
  )

  @doc false
  def redact_sensitive_keys(payload) when is_map(payload) do
    Map.new(payload, fn {k, v} ->
      key_str = to_string(k) |> String.downcase()

      cond do
        Enum.any?(@sensitive_keys, &(key_str == &1 or String.contains?(key_str, &1))) ->
          {k, "[REDACTED]"}

        is_map(v) ->
          {k, redact_sensitive_keys(v)}

        is_binary(v) and looks_like_secret?(v) ->
          {k, redact_credential_in_value(v)}

        true ->
          {k, v}
      end
    end)
  end

  def redact_sensitive_keys(payload), do: payload

  @doc false
  # URLs with embedded credentials: ?key=... or ?token=...
  def redact_credential_in_value(val) do
    val
    |> String.replace(
      ~r/([?&])(key|token|secret|password|api_key|access_token)=([^&\s]+)/i,
      "\\1\\2=[REDACTED]"
    )
    |> String.replace(
      ~r/(Bearer\s+)\S+/i,
      "\\1[REDACTED]"
    )
  end

  @doc false
  # Heuristic: values that look like API keys / tokens
  def looks_like_secret?(val) do
    String.match?(val, ~r/(Bearer\s|sk-|xoxb-|ghp_|gho_|glpat-|EAAB|bot\d+:)/i) or
    String.match?(val, ~r/[?&](key|token|secret|password)=/i)
  end
end