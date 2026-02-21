defmodule Swarmclaw.Channel.Feishu do
  @moduledoc """
  Feishu (Lark) channel via Event Subscription webhook.

  Feishu calls `POST /channels/feishu/webhook` when messages arrive.
  Outbound uses the Feishu Open Platform messaging API.

  ## Config
    config :swarmclaw, :channels,
      feishu: [
        enabled: true,
        app_id: "cli_...",
        app_secret: "...",
        verification_token: "...",  # event subscription verification
        default_agent: "default",
        allow_from: []
      ]
  """
  use Swarmclaw.Channel.Base
  alias Swarmclaw.SecretString
  require Logger

  @api_base "https://open.feishu.cn/open-apis"
  @max_len 4000

  @impl Swarmclaw.Channel.Behaviour
  def channel_name, do: "feishu"

  @impl GenServer
  def init(opts) do
    state = %{
      channel: channel_name(),
      default_agent: Keyword.get(opts, :default_agent, "default"),
      app_id: Keyword.get(opts, :app_id, ""),
      app_secret: SecretString.wrap(Keyword.get(opts, :app_secret, "")),
      verification_token: SecretString.wrap(Keyword.get(opts, :verification_token, "")),
      allow_from: Keyword.get(opts, :allow_from, []),
      access_token: nil,
      token_expires_at: 0
    }
    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def send_message(state, open_id, text) do
    state = ensure_token(state)
    chunks = Swarmclaw.Channel.Behaviour.split_message(text, @max_len)
    Enum.each(chunks, fn chunk ->
      url = "#{@api_base}/im/v1/messages?receive_id_type=open_id"
      headers = [{"Authorization", "Bearer #{state.access_token}"}]
      body = %{
        receive_id: open_id,
        msg_type: "text",
        content: Jason.encode!(%{text: chunk})
      }
      case Req.post(url, json: body, headers: headers) do
        {:ok, %{status: 200}} -> :ok
        {:ok, resp} -> Logger.error("[feishu] send failed: #{inspect(resp.body)}")
        {:error, r} -> Logger.error("[feishu] send error: #{inspect(r)}")
      end
    end)
    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def handle_inbound(payload, state) do
    case payload do
      # Challenge for URL verification
      %{"challenge" => challenge, "token" => _} ->
        Logger.info("[feishu] challenge: #{challenge}")

      %{"event" => %{"message" => %{"message_type" => "text", "content" => content}} = event} ->
        text = content |> Jason.decode!() |> Map.get("text", "")
        sender = get_in(event, ["sender", "sender_id", "open_id"]) || ""
        if Swarmclaw.Channel.Behaviour.allowed?(state.allow_from, sender) and text != "" do
          dispatch_to_agent(state, sender, text)
        end

      _ ->
        :ignore
    end
    state
  end

  defp ensure_token(%{access_token: nil} = state), do: refresh_token(state)
  defp ensure_token(%{token_expires_at: exp} = state) do
    if System.system_time(:second) >= exp - 60, do: refresh_token(state), else: state
  end

  defp refresh_token(state) do
    url = "#{@api_base}/auth/v3/tenant_access_token/internal"
    case Req.post(url, json: %{app_id: state.app_id, app_secret: SecretString.expose(state.app_secret)}) do
      {:ok, %{status: 200, body: %{"tenant_access_token" => token, "expire" => exp}}} ->
        %{state | access_token: token, token_expires_at: System.system_time(:second) + exp}
      _ ->
        Logger.error("[feishu] failed to get access token")
        state
    end
  end
end
