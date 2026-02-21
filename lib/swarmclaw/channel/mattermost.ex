defmodule Swarmclaw.Channel.Mattermost do
  @moduledoc """
  Mattermost channel via Outgoing Webhooks (inbound) and REST API (outbound).

  Mattermost calls `POST /channels/mattermost/webhook` when messages match
  a configured trigger word. Outbound uses the Mattermost REST API.

  ## Config
    config :swarmclaw, :channels,
      mattermost: [
        enabled: true,
        url: "https://mattermost.example.com",
        bot_token: "xoxb-...",         # Personal access token or bot token
        outgoing_webhook_token: "...",  # from Mattermost outgoing webhook settings
        default_agent: "default",
        allow_from: [],    # [] = all; list of Mattermost user IDs
        team_id: nil,      # optional, restrict to a team
        channel_id: nil    # optional, restrict to a channel
      ]

  ## Setup
  In Mattermost: Integrations → Outgoing Webhooks → Add Outgoing Webhook.
  Set Callback URLs to `http://your-server:4000/channels/mattermost/webhook`.
  """
  use Swarmclaw.Channel.Base
  alias Swarmclaw.SecretString
  require Logger

  @max_len 4000

  @impl Swarmclaw.Channel.Behaviour
  def channel_name, do: "mattermost"

  @impl GenServer
  def init(opts) do
    state = %{
      channel: channel_name(),
      default_agent: Keyword.get(opts, :default_agent, "default"),
      url: Keyword.get(opts, :url, ""),
      bot_token: SecretString.wrap(Keyword.get(opts, :bot_token, "")),
      outgoing_webhook_token: SecretString.wrap(Keyword.get(opts, :outgoing_webhook_token, "")),
      allow_from: Keyword.get(opts, :allow_from, []),
      team_id: Keyword.get(opts, :team_id),
      channel_id: Keyword.get(opts, :channel_id)
    }
    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def send_message(state, channel_id, text) do
    # channel_id is the Mattermost channel ID to post to
    url = "#{state.url}/api/v4/posts"
    headers = [{"Authorization", "Bearer #{SecretString.expose(state.bot_token)}"}]
    chunks = Swarmclaw.Channel.Behaviour.split_message(text, @max_len)
    Enum.each(chunks, fn chunk ->
      body = %{channel_id: channel_id, message: chunk}
      case Req.post(url, json: body, headers: headers) do
        {:ok, %{status: s}} when s in [200, 201] -> :ok
        {:ok, resp} -> Logger.error("[mattermost] send failed: #{inspect(resp.body)}")
        {:error, r} -> Logger.error("[mattermost] send error: #{inspect(r)}")
      end
    end)
    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def handle_inbound(payload, state) do
    # Mattermost outgoing webhook payload is form-encoded; we expect it decoded to a map
    token = Map.get(payload, "token", "")
    user_id = Map.get(payload, "user_id", "")
    channel_id = Map.get(payload, "channel_id", "")
    text = Map.get(payload, "text", "") |> String.trim()

    cond do
      not SecretString.empty?(state.outgoing_webhook_token) and
        not Plug.Crypto.secure_compare(token, SecretString.expose(state.outgoing_webhook_token)) ->
        Logger.warning("[mattermost] invalid webhook token")

      text == "" ->
        :ignore

      not Swarmclaw.Channel.Behaviour.allowed?(state.allow_from, user_id) ->
        Logger.info("[mattermost] blocked user #{user_id}")

      true ->
        dispatch_to_agent(state, channel_id, text)
    end
    state
  end
end
