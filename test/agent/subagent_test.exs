defmodule Swarmclaw.Agent.SubagentTest do
  use ExUnit.Case, async: false

  alias Swarmclaw.Agent.Subagent

  describe "allowed_tools/0" do
    test "returns the restricted tool set" do
      tools = Subagent.allowed_tools()
      assert is_list(tools)

      # Must include safe tools
      for tool <- ~w(file_read file_write file_list web_search web_fetch memory_store memory_recall request) do
        assert tool in tools, "Expected '#{tool}' in allowed_tools"
      end

      # Must NOT include dangerous tools
      refute "shell" in tools
      refute "spawn" in tools
      refute "mcp_call" in tools
    end

    test "returns exactly 8 tools" do
      assert length(Subagent.allowed_tools()) == 8
    end
  end

  describe "spawn/2" do
    test "returns {:ok, subagent_id} with a hex string ID" do
      # This spawns a real task under ToolSupervisor, which will fail
      # at the provider call level (no real provider), but spawn itself succeeds.
      {:ok, sub_id} = Subagent.spawn("Test task: say hello")

      assert is_binary(sub_id)
      assert String.length(sub_id) == 8
      assert Regex.match?(~r/^[0-9a-f]{8}$/, sub_id)
    end

    test "accepts options: label, parent_agent" do
      {:ok, sub_id} = Subagent.spawn("Another task",
        label: "test-label",
        parent_agent: "agent-42"
      )

      assert is_binary(sub_id)
    end

    test "generates unique IDs for multiple spawns" do
      ids =
        for _ <- 1..5 do
          {:ok, id} = Subagent.spawn("Task #{:rand.uniform(1000)}")
          id
        end

      # All IDs should be unique
      assert length(Enum.uniq(ids)) == 5
    end
  end
end
