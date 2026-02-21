defmodule Swarmclaw.Gateway.PayloadParserTest do
  use ExUnit.Case, async: true

  alias Swarmclaw.Gateway.PayloadParser

  test "parses telegram message text" do
    raw = ~s({"update_id":1,"message":{"text":"hello tg"}})

    parsed = PayloadParser.parse(raw)

    assert parsed.channel == "webhook.telegram"
    assert parsed.message == "hello tg"
  end

  test "parses telegram callback data" do
    raw = ~s({"update_id":2,"callback_query":{"data":"approve"}})

    parsed = PayloadParser.parse(raw)

    assert parsed.channel == "webhook.telegram"
    assert parsed.message == "approve"
  end

  test "parses discord content" do
    raw = ~s({"guild_id":"g1","channel_id":"c1","content":"hello discord"})

    parsed = PayloadParser.parse(raw)

    assert parsed.channel == "webhook.discord"
    assert parsed.message == "hello discord"
  end

  test "falls back to generic payload text" do
    raw = ~s({"content":"generic content"})

    parsed = PayloadParser.parse(raw)

    assert parsed.channel == "webhook"
    assert parsed.message == "generic content"
  end

  test "falls back to raw body on invalid json" do
    raw = "plain message"

    parsed = PayloadParser.parse(raw)

    assert parsed.channel == "webhook"
    assert parsed.message == "plain message"
    assert parsed.payload == nil
  end
end
