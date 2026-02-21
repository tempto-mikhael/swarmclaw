defmodule Swarmclaw.Channel.QQ do
  @moduledoc """
  QQ channel via OneBot v11 HTTP adapter (e.g. go-cqhttp).

  The OneBot adapter calls `POST /channels/qq/webhook` for inbound events.
  Outbound uses the OneBot HTTP API to send messages.

  ## Config
    config :swarmclaw, :channels,
      qq: [
        enabled: true,
        base_url: "http://localhost:5700",  # OneBot HTTP API base
        access_token: "",                    # optional, if configured in go-cqhttp
        default_agent: "default",
        allow_from: [],     # [] = all; list of QQ user IDs (strings) to whitelist
        # Set to true to also respond to group messages (in addition to private)
        allow_group: true
      ]

  ## Setup
  Install go-cqhttp (https://github.com/Mrs4s/go-cqhttp), configure it to use
  HTTP communication mode, and point its post_url to
  `http://your-server:4000/channels/qq/webhook`.
  """
  use Swarmclaw.Channel.Base
  alias Swarmclaw.SecretString
  require Logger

  @impl Swarmclaw.Channel.Behaviour
  def channel_name, do: "qq"

  @impl GenServer
  def init(opts) do
    state = %{
      channel: channel_name(),
      default_agent: Keyword.get(opts, :default_agent, "default"),
      base_url: Keyword.get(opts, :base_url, "http://localhost:5700"),
      access_token: SecretString.wrap(Keyword.get(opts, :access_token, "")),
      allow_from: Keyword.get(opts, :allow_from, []),
      allow_group: Keyword.get(opts, :allow_group, true)
    }
    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def send_message(state, target_id, text) do
    # target_id may be "user:12345" (private) or "group:12345"
    {message_type, real_id} =
      case String.split(target_id, ":", parts: 2) do
        ["group", id] -> {"group", id}
        ["user", id] -> {"private", id}
        _ -> {"private", target_id}
      end

    url = "#{state.base_url}/send_msg"
    headers = onebot_headers(state)
    body = %{message_type: message_type, user_id: real_id, message: text}
    body = if message_type == "group", do: Map.put(body, :group_id, real_id), else: body

    case Req.post(url, json: body, headers: headers) do
      {:ok, %{status: 200, body: %{"status" => "ok"}}} -> :ok
      {:ok, resp} -> Logger.error("[qq] send failed: #{inspect(resp.body)}")
      {:error, r} -> Logger.error("[qq] send error: #{inspect(r)}")
    end
    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def handle_inbound(payload, state) do
    case payload do
      %{"post_type" => "message", "message_type" => "private", "user_id" => uid, "raw_message" => text} ->
        sender = to_string(uid)
        if Swarmclaw.Channel.Behaviour.allowed?(state.allow_from, sender) do
          dispatch_to_agent(state, "user:#{sender}", text)
        end

      %{"post_type" => "message", "message_type" => "group", "group_id" => gid, "user_id" => uid, "raw_message" => text} ->
        if state.allow_group do
          sender = to_string(uid)
          if Swarmclaw.Channel.Behaviour.allowed?(state.allow_from, sender) do
            dispatch_to_agent(state, "group:#{gid}", text)
          end
        end

      _ ->
        :ignore
    end
    state
  end

  defp onebot_headers(%{access_token: token}) do
    if SecretString.empty?(token), do: [], else: [{"Authorization", "Bearer #{SecretString.expose(token)}"}]
  end
end
