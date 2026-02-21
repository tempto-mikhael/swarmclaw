defmodule Swarmclaw.Channel.Slack do
  @moduledoc """
  Slack channel via Events API (webhook mode).

  Slack sends events to `POST /channels/slack/webhook`.
  Outbound uses the Slack Web API (chat.postMessage).

  ## Config
    config :swarmclaw, :channels,
      slack: [
        enabled: true,
        bot_token: "xoxb-...",         # Bot User OAuth Token
        signing_secret: "abc123...",   # for request signature verification
        default_agent: "default",
        allow_from: [],                # [] = all; ["C12345"] = channel whitelist
        bot_user_id: nil               # auto-skips messages from self if set
      ]
  """
  use Swarmclaw.Channel.Base
  alias Swarmclaw.SecretString
  require Logger

  @slack_api "https://slack.com/api"
  @max_len 3000

  @impl Swarmclaw.Channel.Behaviour
  def channel_name, do: "slack"

  @impl GenServer
  def init(opts) do
    state = %{
      channel: channel_name(),
      default_agent: Keyword.get(opts, :default_agent, "default"),
      bot_token: SecretString.wrap(Keyword.get(opts, :bot_token, "")),
      signing_secret: SecretString.wrap(Keyword.get(opts, :signing_secret, "")),
      allow_from: Keyword.get(opts, :allow_from, []),
      bot_user_id: Keyword.get(opts, :bot_user_id)
    }
    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def send_message(state, channel_id, text) do
    chunks = Swarmclaw.Channel.Behaviour.split_message(text, @max_len)
    Enum.each(chunks, fn chunk ->
      url = "#{@slack_api}/chat.postMessage"
      headers = [{"Authorization", "Bearer #{SecretString.expose(state.bot_token)}"}]
      case Req.post(url, json: %{channel: channel_id, text: chunk}, headers: headers) do
        {:ok, %{status: 200, body: %{"ok" => true}}} -> :ok
        {:ok, resp} -> Logger.error("[slack] send failed: #{inspect(resp.body)}")
        {:error, r} -> Logger.error("[slack] send error: #{inspect(r)}")
      end
    end)
    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def handle_inbound(payload, state) do
    case payload do
      # URL verification challenge (required when first registering webhook)
      %{"type" => "url_verification", "challenge" => challenge} ->
        # The endpoint will need to return this; store it as last challenge
        Logger.info("[slack] url_verification challenge=#{challenge}")

      %{"event" => %{"type" => "message"} = event} ->
        process_message_event(event, state)

      %{"event" => %{"type" => "app_mention"} = event} ->
        process_message_event(event, state)

      _ ->
        :ignore
    end
    state
  end

  defp process_message_event(event, state) do
    user = Map.get(event, "user")
    channel_id = Map.get(event, "channel")
    text = Map.get(event, "text", "") |> strip_mention(state.bot_user_id)
    subtype = Map.get(event, "subtype")

    # Ignore bot messages and message edits
    if is_nil(subtype) and user != state.bot_user_id and text != "" do
      if Swarmclaw.Channel.Behaviour.allowed?(state.allow_from, channel_id) do
        dispatch_to_agent(state, channel_id, text)
      else
        Logger.info("[slack] blocked channel #{channel_id}")
      end
    end
  end

  defp strip_mention(text, nil), do: String.trim(text)
  defp strip_mention(text, bot_user_id) do
    text
    |> String.replace("<@#{bot_user_id}>", "")
    |> String.trim()
  end
end
