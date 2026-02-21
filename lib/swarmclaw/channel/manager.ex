defmodule Swarmclaw.Channel.Manager do
  @moduledoc """
  Reads channel configuration at startup and starts each enabled channel
  under the ChannelSupervisor DynamicSupervisor.

  Config shape in config.exs / runtime.exs:

    config :swarmclaw, :channels,
      telegram:   [enabled: true, bot_token: "...", default_agent: "my-agent"],
      discord:    [enabled: true, bot_token: "...", default_agent: "my-agent"],
      slack:      [enabled: true, bot_token: "...", signing_secret: "...", default_agent: "my-agent"],
      email:      [enabled: true, imap_host: "...", smtp_host: "...", ...],
      feishu:     [enabled: true, app_id: "...", app_secret: "...", ...],
      dingtalk:   [enabled: true, access_token: "...", secret: "...", ...],
      whatsapp:   [enabled: true, phone_id: "...", access_token: "...", ...],
      qq:         [enabled: true, base_url: "http://localhost:5700", ...],
      mattermost: [enabled: true, url: "...", bot_token: "...", ...]
  """
  use GenServer
  require Logger

  @channel_modules %{
    telegram:   Swarmclaw.Channel.Telegram,
    discord:    Swarmclaw.Channel.Discord,
    slack:      Swarmclaw.Channel.Slack,
    email:      Swarmclaw.Channel.Email,
    feishu:     Swarmclaw.Channel.Feishu,
    dingtalk:   Swarmclaw.Channel.DingTalk,
    whatsapp:   Swarmclaw.Channel.WhatsApp,
    qq:         Swarmclaw.Channel.QQ,
    mattermost: Swarmclaw.Channel.Mattermost
  }

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    channels_cfg = Application.get_env(:swarmclaw, :channels, [])
    started = start_channels(channels_cfg)
    Logger.info("ChannelManager started #{map_size(started)} channel(s): #{inspect(Map.keys(started))}")
    {:ok, %{channels: started}}
  end

  defp start_channels(cfg) do
    Enum.reduce(cfg, %{}, fn {name, opts}, acc ->
      if Keyword.get(opts, :enabled, false) do
        mod = Map.get(@channel_modules, name)
        if mod do
          child_spec = {mod, opts}
          case DynamicSupervisor.start_child(Swarmclaw.ChannelSupervisor, child_spec) do
            {:ok, pid} ->
              Logger.info("Channel #{name} started (pid=#{inspect(pid)})")
              Map.put(acc, name, pid)
            {:error, reason} ->
              Logger.error("Channel #{name} failed to start: #{inspect(reason)}")
              acc
          end
        else
          Logger.warning("No channel module for #{name}")
          acc
        end
      else
        acc
      end
    end)
  end
end
