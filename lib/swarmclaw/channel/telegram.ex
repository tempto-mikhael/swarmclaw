defmodule Swarmclaw.Channel.Telegram do
  @moduledoc """
  Telegram Bot channel.

  ## Modes
  - **polling** (default): long-polls getUpdates — no public URL required.
  - **webhook**: `POST /channels/telegram/webhook` dispatches via Channel.Router.

  ## Config
    config :swarmclaw, :channels,
      telegram: [
        enabled: true,
        bot_token: "123:ABC...",
        default_agent: "default",
        mode: :polling,         # :polling | :webhook
        allow_from: [],         # [] = allow everyone; ["1234"] = whitelist chat IDs
        poll_timeout: 30        # long-poll seconds
      ]
  """
  use Swarmclaw.Channel.Base
  alias Swarmclaw.SecretString
  require Logger

  @api_base "https://api.telegram.org/bot"
  @max_len 4096

  @impl Swarmclaw.Channel.Behaviour
  def channel_name, do: "telegram"

  @impl GenServer
  def init(opts) do
    state = %{
      channel: channel_name(),
      default_agent: Keyword.get(opts, :default_agent, "default"),
      bot_token: SecretString.wrap(Keyword.get(opts, :bot_token, "")),
      mode: Keyword.get(opts, :mode, :polling),
      allow_from: Keyword.get(opts, :allow_from, []),
      poll_timeout: Keyword.get(opts, :poll_timeout, 30),
      offset: 0
    }
    if state.mode == :polling and not SecretString.empty?(state.bot_token) do
      send(self(), :poll)
    end
    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def send_message(state, chat_id, text) do
    chunks = Swarmclaw.Channel.Behaviour.split_message(text, @max_len)
    Enum.each(chunks, fn chunk ->
      url = "#{@api_base}#{SecretString.expose(state.bot_token)}/sendMessage"
      case Req.post(url, json: %{chat_id: chat_id, text: chunk, parse_mode: "HTML"}) do
        {:ok, %{status: 200}} -> :ok
        {:ok, resp} -> Logger.error("[telegram] send failed: #{inspect(resp.body)}")
        {:error, reason} -> Logger.error("[telegram] send error: #{inspect(reason)}")
      end
    end)
    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def handle_inbound(payload, state) do
    case payload do
      %{"message" => %{"chat" => %{"id" => chat_id}, "text" => text}} ->
        sender = to_string(chat_id)
        if Swarmclaw.Channel.Behaviour.allowed?(state.allow_from, sender) do
          dispatch_to_agent(state, sender, text)
        else
          Logger.info("[telegram] blocked #{sender}")
        end

      _ ->
        Logger.debug("[telegram] ignoring payload type")
    end
    state
  end

  # Long-polling loop
  @impl GenServer
  def handle_info(:poll, state) do
    {updates, new_offset} = fetch_updates(state)
    new_state = %{state | offset: new_offset}
    Enum.each(updates, &handle_inbound(&1, new_state))
    Process.send_after(self(), :poll, 50)
    {:noreply, new_state}
  end

  defp fetch_updates(state) do
    url = "#{@api_base}#{SecretString.expose(state.bot_token)}/getUpdates"
    params = [offset: state.offset, timeout: state.poll_timeout, allowed_updates: ["message"]]
    recv_ms = (state.poll_timeout + 10) * 1_000

    case Req.get(url, params: params, receive_timeout: recv_ms) do
      {:ok, %{status: 200, body: %{"ok" => true, "result" => updates}}} ->
        new_offset =
          case Enum.map(updates, & &1["update_id"]) do
            [] -> state.offset
            ids -> Enum.max(ids) + 1
          end
        {updates, new_offset}

      {:ok, resp} ->
        Logger.warning("[telegram] getUpdates unexpected #{resp.status}")
        {[], state.offset}

      {:error, reason} ->
        Logger.error("[telegram] getUpdates error: #{inspect(reason)}")
        {[], state.offset}
    end
  end
end
