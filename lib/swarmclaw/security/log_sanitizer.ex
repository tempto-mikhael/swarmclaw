defmodule Swarmclaw.Security.LogSanitizer do
  @moduledoc """
  Logger backend filter that scrubs common credential patterns from log messages.

  This is a defense-in-depth measure — the primary protections are:
  1. `SecretString` wrapping at the point of storage
  2. `redact_sensitive_keys/1` in the approval audit log
  3. `format_status/2` callbacks in GenServers holding secrets

  This filter catches any residual leaks that slip past those layers.

  ## Setup

  Add to your Logger configuration:

      config :logger, :console,
        format: "$time $metadata[$level] $message\\n",
        metadata: [:request_id, :agent_id]

  Then in Application.start, before starting the supervision tree:

      :logger.add_primary_filter(:credential_scrub, {&LogSanitizer.filter/2, []})
  """

  @doc """
  Scrubs common credential patterns from log messages.

  Patterns redacted:
  - Bearer tokens: `Bearer sk-abc123...` → `Bearer [REDACTED]`
  - API key params: `?key=abc123` → `?key=[REDACTED]`
  - Known key prefixes: `sk-...`, `xoxb-...`, `ghp_...`, `EAAB...`
  """
  @spec scrub(String.t()) :: String.t()
  def scrub(message) when is_binary(message) do
    message
    # Bearer tokens in headers
    |> String.replace(~r/(Bearer\s+)\S+/i, "\\1[REDACTED]")
    # URL query params with sensitive names
    |> String.replace(
      ~r/([?&])(key|token|secret|password|api_key|access_token|bot_token)=([^&\s"']+)/i,
      "\\1\\2=[REDACTED]"
    )
    # Known API key format prefixes (OpenAI, Slack, GitHub, etc.)
    |> String.replace(
      ~r/\b(sk-[a-zA-Z0-9]{20,}|xoxb-[a-zA-Z0-9\-]+|ghp_[a-zA-Z0-9]{36}|gho_[a-zA-Z0-9]{36}|glpat-[a-zA-Z0-9\-]{20,}|EAAB[a-zA-Z0-9]+)\b/,
      "[REDACTED]"
    )
    # x-api-key / x-subscription-token header values in logged maps
    |> String.replace(
      ~r/("(?:x-api-key|x-subscription-token|authorization)"\s*(?:,|=>)\s*)"[^"]*"/i,
      "\\1\"[REDACTED]\""
    )
  end

  def scrub(other), do: other

  @doc """
  Erlang :logger filter callback. Compatible with `:logger.add_primary_filter/2`.

  Returns `:ignore` to drop the event, or the modified event to pass through.
  """
  def filter(%{msg: {:string, msg}} = event, _extra) do
    %{event | msg: {:string, scrub(IO.chardata_to_string(msg))}}
  end

  def filter(%{msg: {:report, report}} = event, _extra) when is_map(report) do
    scrubbed =
      Map.new(report, fn
        {k, v} when is_binary(v) -> {k, scrub(v)}
        other -> other
      end)

    %{event | msg: {:report, scrubbed}}
  end

  def filter(event, _extra), do: event
end
