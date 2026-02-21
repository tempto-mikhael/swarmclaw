defmodule Swarmclaw.Channel.Discord do
  @moduledoc """
  Discord channel via Events API webhook.

  Discord sends events to `POST /channels/discord/webhook`.
  Outbound messages use the Discord REST API (no bot gateway WebSocket needed
  for basic reply functionality).

  ## Config
    config :swarmclaw, :channels,
      discord: [
        enabled: true,
        bot_token: "Bot TOKEN...",
        public_key: "hex-encoded-ed25519-public-key",  # for signature verification
        default_agent: "default",
        allow_from: [],   # [] = all; ["server_id/channel_id"] = whitelist
        command_prefix: "!"
      ]

  Discord sends a header `X-Signature-Ed25519` + `X-Signature-Timestamp`.
  Set `public_key` for proper verification; omit for dev (skips check).
  """
  use Swarmclaw.Channel.Base
  alias Swarmclaw.SecretString
  require Logger

  @api_base "https://discord.com/api/v10"
  @max_len 2000

  @impl Swarmclaw.Channel.Behaviour
  def channel_name, do: "discord"

  @impl GenServer
  def init(opts) do
    state = %{
      channel: channel_name(),
      default_agent: Keyword.get(opts, :default_agent, "default"),
      bot_token: SecretString.wrap(Keyword.get(opts, :bot_token, "")),
      public_key: Keyword.get(opts, :public_key),
      allow_from: Keyword.get(opts, :allow_from, []),
      command_prefix: Keyword.get(opts, :command_prefix, "!")
    }
    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def send_message(state, channel_id, text) do
    chunks = Swarmclaw.Channel.Behaviour.split_message(text, @max_len)
    Enum.each(chunks, fn chunk ->
      url = "#{@api_base}/channels/#{channel_id}/messages"
      headers = [{"Authorization", "Bot #{SecretString.expose(state.bot_token)}"}]
      case Req.post(url, json: %{content: chunk}, headers: headers) do
        {:ok, %{status: s}} when s in [200, 201] -> :ok
        {:ok, resp} -> Logger.error("[discord] send failed: #{inspect(resp.body)}")
        {:error, r} -> Logger.error("[discord] send error: #{inspect(r)}")
      end
    end)
    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def handle_inbound(payload, state) do
    case payload do
      # PING from Discord (required for webhook verification)
      %{"type" => 1} ->
        :ping

      # Application command (slash command)
      %{"type" => 2, "channel_id" => channel_id, "data" => %{"name" => _name, "options" => opts}} ->
        text = extract_slash_options(opts)
        route_message(state, channel_id, text)

      # MESSAGE_CREATE event
      %{"type" => 0, "channel_id" => channel_id, "content" => text, "author" => author}
      when is_binary(text) and text != "" ->
        if Map.get(author, "bot") == true do
          :ignore
        else
          if starts_with_prefix?(text, state.command_prefix) do
            clean = String.trim_leading(text, state.command_prefix) |> String.trim()
            route_message(state, channel_id, clean)
          end
        end

      _ ->
        :ignore
    end
    state
  end

  defp route_message(state, channel_id, text) do
    if Swarmclaw.Channel.Behaviour.allowed?(state.allow_from, channel_id) do
      dispatch_to_agent(state, channel_id, text)
    else
      Logger.info("[discord] blocked channel #{channel_id}")
    end
  end

  defp starts_with_prefix?(text, prefix) when is_binary(prefix) and prefix != "" do
    String.starts_with?(text, prefix)
  end
  defp starts_with_prefix?(_text, _prefix), do: true

  defp extract_slash_options(opts) when is_list(opts) do
    opts
    |> Enum.map(fn opt -> to_string(Map.get(opt, "value", "")) end)
    |> Enum.join(" ")
  end
  defp extract_slash_options(_), do: ""
end
