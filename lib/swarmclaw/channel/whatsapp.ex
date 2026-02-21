defmodule Swarmclaw.Channel.WhatsApp do
  @moduledoc """
  WhatsApp Business Platform channel via Meta Cloud API webhook.

  Meta sends events to `POST /channels/whatsapp/webhook`.
  Outbound uses the WhatsApp Cloud API (v20+).

  ## Config
    config :swarmclaw, :channels,
      whatsapp: [
        enabled: true,
        phone_number_id: "1234567890",   # from Meta developer portal
        access_token: "EAABxx...",       # permanent system user token
        verify_token: "my-verify-token", # for webhook challenge
        default_agent: "default",
        allow_from: []                   # [] = all; phone numbers in E.164
      ]
  """
  use Swarmclaw.Channel.Base
  alias Swarmclaw.SecretString
  require Logger

  @api_base "https://graph.facebook.com/v20.0"
  @max_len 4096

  @impl Swarmclaw.Channel.Behaviour
  def channel_name, do: "whatsapp"

  @impl GenServer
  def init(opts) do
    state = %{
      channel: channel_name(),
      default_agent: Keyword.get(opts, :default_agent, "default"),
      phone_number_id: Keyword.get(opts, :phone_number_id, ""),
      access_token: SecretString.wrap(Keyword.get(opts, :access_token, "")),
      verify_token: SecretString.wrap(Keyword.get(opts, :verify_token, "")),
      allow_from: Keyword.get(opts, :allow_from, [])
    }
    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def send_message(state, to_phone, text) do
    chunks = Swarmclaw.Channel.Behaviour.split_message(text, @max_len)
    url = "#{@api_base}/#{state.phone_number_id}/messages"
    headers = [{"Authorization", "Bearer #{SecretString.expose(state.access_token)}"}]
    Enum.each(chunks, fn chunk ->
      body = %{
        messaging_product: "whatsapp",
        to: to_phone,
        type: "text",
        text: %{preview_url: false, body: chunk}
      }
      case Req.post(url, json: body, headers: headers) do
        {:ok, %{status: 200}} -> :ok
        {:ok, resp} -> Logger.error("[whatsapp] send failed: #{inspect(resp.body)}")
        {:error, r} -> Logger.error("[whatsapp] send error: #{inspect(r)}")
      end
    end)
    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def handle_inbound(payload, state) do
    # Meta webhook verification GET + POST events
    case payload do
      %{"entry" => entries} ->
        entries
        |> Enum.flat_map(fn entry -> Map.get(entry, "changes", []) end)
        |> Enum.each(fn change -> process_change(change, state) end)

      _ ->
        :ignore
    end
    state
  end

  defp process_change(%{"value" => %{"messages" => messages}}, state) do
    Enum.each(messages, fn msg ->
      from = Map.get(msg, "from", "")
      text =
        case msg do
          %{"type" => "text", "text" => %{"body" => body}} -> body
          _ -> ""
        end
      if Swarmclaw.Channel.Behaviour.allowed?(state.allow_from, from) and text != "" do
        dispatch_to_agent(state, from, text)
      end
    end)
  end
  defp process_change(_change, _state), do: :ignore
end
