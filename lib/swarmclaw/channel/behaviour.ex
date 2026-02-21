defmodule Swarmclaw.Channel.Behaviour do
  @moduledoc """
  Behaviour that all channel adapters must implement.

  A channel is a chat platform integration (Telegram, Discord, Slack, etc.)
  that:
    - Receives inbound messages from the platform (via webhook or polling)
    - Routes them to the appropriate agent via Swarmclaw.Agent.send_message/3
    - Sends outbound messages back to the platform when an agent replies

  Each channel is a supervised GenServer registered under:
    {:channel, channel_name()} in Swarmclaw.Registry
  """

  @type chat_id :: String.t()
  @type text :: String.t()

  @doc "Unique lowercase identifier, e.g. \"telegram\", \"discord\""
  @callback channel_name() :: String.t()

  @doc "OTP start_link — channel becomes a supervised GenServer"
  @callback start_link(opts :: keyword()) :: GenServer.on_start()

  @doc "Send a reply message — state is the GenServer state map"
  @callback send_message(state :: map(), chat_id :: chat_id(), text :: text()) ::
              {:ok, map()} | {{:error, term()}, map()}

  @doc "Handle an inbound platform event; returns updated state"
  @callback handle_inbound(payload :: map(), state :: map()) :: map()

  @doc """
  Shared helper: parse allow_from config and decide whether the sender is permitted.
  """
  def allowed?(allow_from, sender_id) do
    case allow_from do
      [] -> true
      list -> Enum.any?(list, &(to_string(&1) == to_string(sender_id)))
    end
  end

  @doc """
  Split text into chunks of at most max_len characters, preferring newline splits.
  """
  def split_message(text, max_len \\ 4000) do
    if String.length(text) <= max_len do
      [text]
    else
      split_message_chunks(text, max_len, [])
    end
  end

  defp split_message_chunks("", _max, acc), do: Enum.reverse(acc)

  defp split_message_chunks(text, max, acc) do
    if String.length(text) <= max do
      Enum.reverse([text | acc])
    else
      {chunk, rest} = split_at(text, max)
      split_message_chunks(rest, max, [chunk | acc])
    end
  end

  defp split_at(text, max) do
    sub = String.slice(text, 0, max)
    # Prefer the last newline; fall back to last space; fall back to hard cut
    cut_pos =
      case :binary.matches(sub, "\n") do
        [] ->
          case :binary.matches(sub, " ") do
            [] -> max
            matches -> elem(List.last(matches), 0)
          end
        matches -> elem(List.last(matches), 0)
      end
    chunk = String.slice(text, 0, cut_pos)
    rest = String.slice(text, cut_pos, String.length(text) - cut_pos) |> String.trim_leading()
    {chunk, rest}
  end
end
