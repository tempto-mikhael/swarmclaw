defmodule Swarmclaw.Gateway.PayloadParser do
  @moduledoc """
  Normalizes incoming webhook payloads into internal message + channel data.

  Supported shapes:
  - Telegram updates (`message.text`, `edited_message.text`, `callback_query.data`)
  - Discord payloads (`content`)
  - Generic payloads (`content`, `text`)
  """

  @spec parse(String.t()) :: %{message: String.t(), channel: String.t(), payload: map() | nil}
  def parse(raw_body) when is_binary(raw_body) do
    case Jason.decode(raw_body) do
      {:ok, payload} when is_map(payload) -> parse_payload(payload, raw_body)
      _ -> %{message: raw_body, channel: "webhook", payload: nil}
    end
  end

  defp parse_payload(payload, raw_body) do
    cond do
      telegram_payload?(payload) ->
        %{
          message: extract_telegram_text(payload) || raw_body,
          channel: "webhook.telegram",
          payload: payload
        }

      discord_payload?(payload) ->
        %{
          message: extract_discord_text(payload) || raw_body,
          channel: "webhook.discord",
          payload: payload
        }

      true ->
        %{
          message: extract_generic_text(payload) || raw_body,
          channel: "webhook",
          payload: payload
        }
    end
  end

  defp telegram_payload?(payload) do
    Map.has_key?(payload, "update_id") or
      is_map(Map.get(payload, "message")) or
      is_map(Map.get(payload, "edited_message")) or
      is_map(Map.get(payload, "callback_query"))
  end

  defp discord_payload?(payload) do
    Map.has_key?(payload, "application_id") or
      Map.has_key?(payload, "guild_id") or
      Map.has_key?(payload, "channel_id")
  end

  defp extract_telegram_text(payload) do
    first_non_empty([
      get_in(payload, ["message", "text"]),
      get_in(payload, ["edited_message", "text"]),
      get_in(payload, ["callback_query", "data"]),
      get_in(payload, ["message", "caption"])
    ])
  end

  defp extract_discord_text(payload) do
    first_non_empty([
      payload["content"],
      get_in(payload, ["data", "name"]),
      get_in(payload, ["data", "custom_id"])
    ])
  end

  defp extract_generic_text(payload) do
    first_non_empty([
      payload["content"],
      payload["text"],
      get_in(payload, ["message", "text"])
    ])
  end

  defp first_non_empty(values) do
    Enum.find_value(values, fn
      value when is_binary(value) ->
        trimmed = String.trim(value)
        if byte_size(trimmed) > 0, do: trimmed, else: nil

      _ -> nil
    end)
  end
end
