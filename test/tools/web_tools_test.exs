defmodule Swarmclaw.Tools.WebToolsTest do
  use ExUnit.Case, async: false

  alias Swarmclaw.Tools.Executor

  setup do
    original_request_guard = Application.get_env(:swarmclaw, Swarmclaw.Tools.RequestGuard)
    original_approval = Application.get_env(:swarmclaw, Swarmclaw.Tools.Approval)

    on_exit(fn ->
      Application.put_env(:swarmclaw, Swarmclaw.Tools.RequestGuard, original_request_guard)
      Application.put_env(:swarmclaw, Swarmclaw.Tools.Approval, original_approval)
      :ok = Swarmclaw.Tools.Approval.reset_session()
    end)

    Application.put_env(:swarmclaw, Swarmclaw.Tools.Approval,
      mode: :full,
      auto_approve: [],
      always_ask: [],
      prompt_module: Swarmclaw.Tools.Approval.PromptAutoYes
    )

    Application.put_env(:swarmclaw, Swarmclaw.Tools.RequestGuard,
      enabled: true,
      allow_schemes: ["http", "https"],
      allow_methods: ["GET"],
      allow_ports: [80, 443],
      allow_private_network: false,
      allow_hosts: :any,
      request_user_agent: "swarmclaw/test",
      timeout_ms: 5_000,
      max_body_bytes: 4_000
    )

    :ok = Swarmclaw.Tools.Approval.reset_session()

    :ok
  end

  describe "web_search tool" do
    test "returns error when BRAVE_API_KEY is not set" do
      # Save and clear env var
      original = System.get_env("BRAVE_API_KEY")

      try do
        System.delete_env("BRAVE_API_KEY")

        task = Executor.execute("web_search", %{"query" => "test search"})
        result = Task.await(task, 10_000)
        assert {:error, "BRAVE_API_KEY not configured"} = result
      after
        if original, do: System.put_env("BRAVE_API_KEY", original)
      end
    end

    test "missing query parameter returns appropriate error" do
      task = Executor.execute("web_search", %{})
      result = Task.await(task, 10_000)
      # Without the required "query" key, it should match the catch-all run_tool clause
      assert {:error, _} = result
    end
  end

  describe "web_fetch tool" do
    test "rejects private network URLs" do
      task = Executor.execute("web_fetch", %{"url" => "http://127.0.0.1/secret"})
      result = Task.await(task, 10_000)
      assert {:error, msg} = result
      assert is_binary(msg)
    end

    test "missing url parameter returns error" do
      task = Executor.execute("web_fetch", %{})
      result = Task.await(task, 10_000)
      assert {:error, _} = result
    end

    test "non-http scheme is rejected" do
      task = Executor.execute("web_fetch", %{"url" => "ftp://files.example.com/data"})
      result = Task.await(task, 10_000)
      assert {:error, msg} = result
      assert is_binary(msg)
    end
  end

  describe "spawn tool" do
    test "spawns a subagent and returns success message" do
      task = Executor.execute("spawn", %{"task" => "Summarize something", "label" => "test-spawn"})
      result = Task.await(task, 10_000)
      assert {:ok, msg} = result
      assert String.contains?(msg, "spawned")
      assert String.contains?(msg, "test-spawn")
    end

    test "missing task parameter returns error" do
      task = Executor.execute("spawn", %{})
      result = Task.await(task, 10_000)
      assert {:error, _} = result
    end
  end

  describe "mcp_call tool" do
    test "returns error for non-existent MCP server" do
      task = Executor.execute("mcp_call", %{
        "server" => "fake_server",
        "tool" => "read_file",
        "arguments" => %{"path" => "/tmp/test"}
      })

      result = Task.await(task, 10_000)
      assert {:error, msg} = result
      assert String.contains?(msg, "server_not_found") or String.contains?(msg, "MCP")
    end
  end

  describe "mcp_list tool" do
    test "returns error for non-existent MCP server" do
      task = Executor.execute("mcp_list", %{"server" => "fake_server"})
      result = Task.await(task, 10_000)
      assert {:error, msg} = result
      assert String.contains?(msg, "server_not_found") or String.contains?(msg, "MCP")
    end
  end
end
