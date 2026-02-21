defmodule Swarmclaw.Channel.BehaviourTest do
  use ExUnit.Case, async: true

  alias Swarmclaw.Channel.Behaviour

  describe "split_message/2" do
    test "short message is returned as-is" do
      assert Behaviour.split_message("hello", 4096) == ["hello"]
    end

    test "exact length message is returned as single chunk" do
      text = String.duplicate("a", 100)
      assert Behaviour.split_message(text, 100) == [text]
    end

    test "message longer than max is split" do
      text = String.duplicate("a", 4200)
      chunks = Behaviour.split_message(text, 4096)
      assert length(chunks) == 2
    end

    test "splits prefer newline" do
      text = "first line\nsecond line\n" <> String.duplicate("c", 20)
      chunks = Behaviour.split_message(text, 12)
      assert length(chunks) >= 2
      assert List.first(chunks) == "first line"
    end

    test "each chunk does not exceed max_len characters" do
      text = Enum.map_join(1..200, "\n", fn i -> "line #{i}" end)
      Behaviour.split_message(text, 100) |> Enum.each(fn chunk ->
        assert String.length(chunk) <= 100
      end)
    end

    test "empty string is returned as-is" do
      assert Behaviour.split_message("", 100) == [""]
    end
  end

  describe "allowed?/2" do
    test "empty allow_from permits anyone" do
      assert Behaviour.allowed?([], "anyone") == true
    end

    test "allow_from contains sender" do
      assert Behaviour.allowed?(["123", "456"], "123") == true
    end

    test "allow_from does not contain sender" do
      assert Behaviour.allowed?(["123", "456"], "999") == false
    end

    test "integer sender IDs converted to string" do
      assert Behaviour.allowed?(["123"], 123) == true
    end
  end
end
