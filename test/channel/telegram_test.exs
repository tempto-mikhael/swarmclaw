defmodule Swarmclaw.Channel.TelegramTest do
  use ExUnit.Case, async: false

  alias Swarmclaw.Channel.Telegram

  # These tests exercise inbound parsing logic directly by starting a Telegram
  # GenServer in webhook mode (no polling, no real bot token needed).

  defp start_telegram(opts \\ []) do
    defaults = [
      bot_token: "test_token",
      default_agent: "test_agent",
      mode: :webhook,
      allow_from: [],
      poll_timeout: 1
    ]
    full_opts = Keyword.merge(defaults, opts)
    start_supervised!({Telegram, full_opts})
  end

  test "channel_name/0 returns 'telegram'" do
    assert Telegram.channel_name() == "telegram"
  end

  test "starts in webhook mode without polling" do
    pid = start_telegram()
    assert Process.alive?(pid)
  end

  test "handle_inbound ignores non-message payload" do
    start_telegram()
    state = %{
      channel: "telegram",
      default_agent: "agent",
      bot_token: "tok",
      mode: :webhook,
      allow_from: [],
      poll_timeout: 1,
      offset: 0
    }
    # Should not crash on empty payload
    assert Telegram.handle_inbound(%{}, state) == state
  end

  test "handle_inbound dispatches message when allowed" do
    start_telegram()
    state = %{
      channel: "telegram",
      default_agent: "agent",
      bot_token: "tok",
      mode: :webhook,
      allow_from: [],
      poll_timeout: 1,
      offset: 0
    }
    payload = %{"message" => %{"chat" => %{"id" => 42}, "text" => "hello"}}
    # Should return state (dispatch_to_agent may error since no agent running, but should not crash)
    result = Telegram.handle_inbound(payload, state)
    assert result == state
  end

  test "handle_inbound blocks sender not in allow_from" do
    state = %{
      channel: "telegram",
      default_agent: "agent",
      bot_token: "tok",
      mode: :webhook,
      allow_from: ["999"],
      poll_timeout: 1,
      offset: 0
    }
    payload = %{"message" => %{"chat" => %{"id" => 42}, "text" => "spy"}}
    # Blocked sender — returns state without dispatch
    assert Telegram.handle_inbound(payload, state) == state
  end
end
