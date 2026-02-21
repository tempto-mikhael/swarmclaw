defmodule Swarmclaw.Channel.DingTalk do
  @moduledoc """
  DingTalk channel via outgoing webhook (群机器人) and custom robot.

  DingTalk calls `POST /channels/dingtalk/webhook` with messages.
  Outbound uses the DingTalk Robot API.

  ## Config
    config :swarmclaw, :channels,
      dingtalk: [
        enabled: true,
        access_token: "...",     # DingTalk robot access token
        secret: "...",           # signing secret (optional but recommended)
        webhook_url: "https://oapi.dingtalk.com/robot/send?access_token=...",
        default_agent: "default",
        allow_from: []           # [] = all; list of user IDs to whitelist
      ]
  """
  use Swarmclaw.Channel.Base
  alias Swarmclaw.SecretString
  require Logger

  @max_len 5000

  @impl Swarmclaw.Channel.Behaviour
  def channel_name, do: "dingtalk"

  @impl GenServer
  def init(opts) do
    state = %{
      channel: channel_name(),
      default_agent: Keyword.get(opts, :default_agent, "default"),
      access_token: SecretString.wrap(Keyword.get(opts, :access_token, "")),
      secret: SecretString.wrap(Keyword.get(opts, :secret, "")),
      webhook_url: Keyword.get(opts, :webhook_url, ""),
      allow_from: Keyword.get(opts, :allow_from, [])
    }
    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def send_message(state, _chat_id, text) do
    # DingTalk group robot sends to the whole group; chat_id ignored.
    url = build_webhook_url(state)
    chunks = Swarmclaw.Channel.Behaviour.split_message(text, @max_len)
    Enum.each(chunks, fn chunk ->
      body = %{msgtype: "text", text: %{content: chunk}}
      case Req.post(url, json: body) do
        {:ok, %{status: 200, body: %{"errcode" => 0}}} -> :ok
        {:ok, resp} -> Logger.error("[dingtalk] send failed: #{inspect(resp.body)}")
        {:error, r} -> Logger.error("[dingtalk] send error: #{inspect(r)}")
      end
    end)
    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def handle_inbound(payload, state) do
    # DingTalk outgoing webhook payload
    sender_id = get_in(payload, ["senderStaffId"]) || get_in(payload, ["senderId"]) || ""
    text =
      case payload do
        %{"text" => %{"content" => content}} -> String.trim(content)
        %{"content" => %{"type" => "text", "text" => %{"content" => content}}} -> String.trim(content)
        _ -> ""
      end

    if Swarmclaw.Channel.Behaviour.allowed?(state.allow_from, sender_id) and text != "" do
      dispatch_to_agent(state, sender_id, text)
    end
    state
  end

  defp build_webhook_url(%{webhook_url: url}) when url != "", do: url
  defp build_webhook_url(%{access_token: token}) do
    "https://oapi.dingtalk.com/robot/send?access_token=#{SecretString.expose(token)}"
  end
end
