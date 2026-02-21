defmodule Swarmclaw.Tools.ShellGuard do
  @moduledoc """
  Guardrails for shell tool execution.

  Controls:
  - allowlist of command binaries
  - explicit blocking of shell metacharacters and multiline payloads
  - max command length
  """

  @app :swarmclaw
  @config_key __MODULE__

  @default_allow ~w(echo ls pwd cat dir whoami)
  @dangerous_tokens [";", "&&", "||", "|", "`", "$(", ">", "<", "\n", "\r"]

  @spec validate(binary()) :: :ok | {:error, binary()}
  def validate(command) when is_binary(command) do
    config = Application.get_env(@app, @config_key, [])
    enabled = Keyword.get(config, :enabled, true)

    if enabled do
      max_length = Keyword.get(config, :max_length, 512)
      allow = Keyword.get(config, :allow_commands, @default_allow)
      trimmed = String.trim(command)

      cond do
        trimmed == "" -> {:error, "Empty command"}
        String.length(trimmed) > max_length -> {:error, "Command exceeds maximum length"}
        dangerous?(trimmed) -> {:error, "Command contains blocked shell tokens"}
        allowed_binary?(trimmed, allow) -> :ok
        true -> {:error, "Command binary not allowed"}
      end
    else
      :ok
    end
  end

  def validate(_), do: {:error, "Invalid command type"}

  @spec timeout_ms() :: non_neg_integer()
  def timeout_ms do
    Application.get_env(@app, @config_key, [])
    |> Keyword.get(:timeout_ms, 10_000)
  end

  @spec max_output_bytes() :: pos_integer()
  def max_output_bytes do
    Application.get_env(@app, @config_key, [])
    |> Keyword.get(:max_output_bytes, 8_000)
  end

  defp dangerous?(command) do
    Enum.any?(@dangerous_tokens, &String.contains?(command, &1))
  end

  defp allowed_binary?(command, allow) when is_list(allow) do
    first =
      command
      |> String.split(~r/\s+/, trim: true)
      |> List.first()

    is_binary(first) and first in allow
  end

  defp allowed_binary?(_command, :all), do: true
  defp allowed_binary?(_command, _), do: false
end
