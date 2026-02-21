defmodule Swarmclaw.Tools.Policy do
  @moduledoc """
  Lightweight pre-execution tool policy.

  Modes:
  - `:allow_all` (default): all tools allowed unless explicitly denied
  - `:allow_list`: only tools in `allow` are allowed
  - `:deny_all`: all tools denied unless explicitly allowed
  """

  @app :swarmclaw
  @policy_key __MODULE__

  @spec allowed?(String.t()) :: boolean()
  def allowed?(tool_name) when is_binary(tool_name) do
    config = Application.get_env(@app, @policy_key, [])
    mode = Keyword.get(config, :mode, :allow_all)
    allow = MapSet.new(Keyword.get(config, :allow, []))
    deny = MapSet.new(Keyword.get(config, :deny, []))

    cond do
      MapSet.member?(deny, tool_name) -> false
      MapSet.member?(allow, tool_name) -> true
      mode == :allow_list -> false
      mode == :deny_all -> false
      true -> true
    end
  end
end