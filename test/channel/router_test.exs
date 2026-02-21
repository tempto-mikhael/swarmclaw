defmodule Swarmclaw.Channel.RouterTest do
  use ExUnit.Case, async: false

  alias Swarmclaw.Channel.Router

  describe "active_channels/0" do
    test "returns a list (may be empty in test env)" do
      result = Router.active_channels()
      assert is_list(result)
    end
  end

  describe "send/3" do
    test "returns :channel_not_found when no channel registered under that name" do
      assert Router.send("nonexistent_channel_xyz", "chat123", "hello") ==
               {:error, :channel_not_found}
    end

    test "returns :invalid_args on bad input" do
      assert Router.send(nil, "chat", "text") == {:error, :invalid_args}
      assert Router.send("ch", "chat", 123) == {:error, :invalid_args}
    end
  end

  describe "handle_inbound/2" do
    test "returns :channel_not_found when no channel registered" do
      assert Router.handle_inbound("nonexistent_zzz", %{"type" => "message"}) ==
               {:error, :channel_not_found}
    end
  end
end
