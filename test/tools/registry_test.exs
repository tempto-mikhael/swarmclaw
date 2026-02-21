defmodule Swarmclaw.Tools.RegistryTest do
  use ExUnit.Case, async: true

  alias Swarmclaw.Tools.Registry

  @expected_builtin_tools ~w(
    shell request file_read file_write file_list
    web_search web_fetch memory_store memory_recall
    cron spawn mcp_call mcp_list
  )

  describe "definitions/0" do
    test "returns a list of tool definitions" do
      defs = Registry.definitions()
      assert is_list(defs)
      assert length(defs) >= length(@expected_builtin_tools)
    end

    test "each definition follows OpenAI function-calling schema" do
      for tool <- Registry.definitions() do
        assert %{"type" => "function", "function" => func} = tool
        assert is_binary(func["name"])
        assert is_binary(func["description"])
        assert is_map(func["parameters"])
        assert func["parameters"]["type"] == "object"
      end
    end
  end

  describe "tool_names/0" do
    test "returns all expected built-in tool names" do
      names = Registry.tool_names()

      for expected <- @expected_builtin_tools do
        assert expected in names,
               "Expected tool '#{expected}' not found. Got: #{inspect(names)}"
      end
    end

    test "returns only strings" do
      for name <- Registry.tool_names() do
        assert is_binary(name)
      end
    end
  end

  describe "get/1" do
    test "returns a definition for a known tool" do
      defn = Registry.get("shell")
      assert defn != nil
      assert get_in(defn, ["function", "name"]) == "shell"
    end

    test "returns nil for an unknown tool" do
      assert Registry.get("nonexistent_tool_xyz") == nil
    end

    test "shell tool has required 'command' parameter" do
      defn = Registry.get("shell")
      params = get_in(defn, ["function", "parameters"])
      assert "command" in Map.get(params, "required", [])
      assert params["properties"]["command"]["type"] == "string"
    end

    test "web_search tool has required 'query' parameter" do
      defn = Registry.get("web_search")
      params = get_in(defn, ["function", "parameters"])
      assert "query" in Map.get(params, "required", [])
    end

    test "spawn tool has required 'task' parameter" do
      defn = Registry.get("spawn")
      params = get_in(defn, ["function", "parameters"])
      assert "task" in Map.get(params, "required", [])
    end

    test "mcp_call tool has required server and tool parameters" do
      defn = Registry.get("mcp_call")
      params = get_in(defn, ["function", "parameters"])
      required = Map.get(params, "required", [])
      assert "server" in required
      assert "tool" in required
    end

    test "file_write tool has required path and content parameters" do
      defn = Registry.get("file_write")
      params = get_in(defn, ["function", "parameters"])
      required = Map.get(params, "required", [])
      assert "path" in required
      assert "content" in required
    end
  end

  describe "count" do
    test "has exactly 13 built-in tools" do
      # If MCP has no connections, definitions == builtin only
      names = Registry.tool_names()
      builtin_count = Enum.count(names, fn n -> n in @expected_builtin_tools end)
      assert builtin_count == 13
    end
  end
end
