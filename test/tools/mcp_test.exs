defmodule Swarmclaw.Tools.MCPTest do
  use ExUnit.Case, async: false

  alias Swarmclaw.Tools.MCP

  # MCP is started in the application supervision tree. We test against
  # the running GenServer with no configured servers (default config).

  describe "server_names/0" do
    test "returns empty list with no configured servers" do
      names = MCP.server_names()
      assert is_list(names)
      # Default config has no servers, so expect empty
      assert names == []
    end
  end

  describe "list_tools/1" do
    test "returns {:error, :server_not_found} for unknown server" do
      assert {:error, :server_not_found} = MCP.list_tools("nonexistent_server")
    end
  end

  describe "call_tool/3" do
    test "returns {:error, :server_not_found} for unknown server" do
      assert {:error, :server_not_found} =
               MCP.call_tool("nonexistent_server", "read_file", %{"path" => "/tmp/test"})
    end
  end
end
