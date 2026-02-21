defmodule Swarmclaw.Channel.Router do
  @moduledoc """
  Routes outbound agent replies to the appropriate channel.

  Agents call:
    Swarmclaw.Channel.Router.send("telegram", chat_id, "Hello!")

  The router looks up the channel GenServer in the Registry and
  dispatches a send_message cast.
  """
  require Logger

  @doc """
  Send `text` to `chat_id` via the named channel.

  Returns :ok or {:error, :channel_not_found | :channel_down}.
  """
  def send(channel, chat_id, text) when is_binary(channel) and is_binary(text) do
    case Registry.lookup(Swarmclaw.Registry, {:channel, channel}) do
      [{pid, _meta}] ->
        GenServer.cast(pid, {:send_message, chat_id, text})
        :ok

      [] ->
        Logger.warning("Channel.Router: no channel registered for #{channel}")
        {:error, :channel_not_found}
    end
  end

  def send(_channel, _chat_id, _text), do: {:error, :invalid_args}

  @doc """
  Dispatch an inbound platform payload to the channel GenServer for processing.
  Called from endpoint webhook routes.
  """
  def handle_inbound(channel, payload) when is_binary(channel) and is_map(payload) do
    case Registry.lookup(Swarmclaw.Registry, {:channel, channel}) do
      [{pid, _}] ->
        GenServer.cast(pid, {:inbound, payload})
        :ok

      [] ->
        Logger.warning("Channel.Router: no channel registered for #{channel}")
        {:error, :channel_not_found}
    end
  end

  @doc "List currently-registered channel names."
  def active_channels do
    # Registry.select match spec: {key_pattern, pid_pattern, value_pattern}
    Registry.select(Swarmclaw.Registry, [{{{:channel, :"$1"}, :_, :_}, [], [:"$1"]}])
  end
end
