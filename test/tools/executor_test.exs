defmodule Swarmclaw.Tools.ExecutorTest do
  use ExUnit.Case, async: false
  
  alias Swarmclaw.Tools.Executor

  defmodule PromptNo do
    @behaviour Swarmclaw.Tools.Approval.Prompt
    @impl true
    def decide(_tool_name, _payload, _channel), do: :no
  end

  setup do
    original = Application.get_env(:swarmclaw, Swarmclaw.Tools.Policy)
    original_approval = Application.get_env(:swarmclaw, Swarmclaw.Tools.Approval)
    original_shell_guard = Application.get_env(:swarmclaw, Swarmclaw.Tools.ShellGuard)
    original_request_guard = Application.get_env(:swarmclaw, Swarmclaw.Tools.RequestGuard)

    on_exit(fn ->
      Application.put_env(:swarmclaw, Swarmclaw.Tools.Policy, original)
      Application.put_env(:swarmclaw, Swarmclaw.Tools.Approval, original_approval)
      Application.put_env(:swarmclaw, Swarmclaw.Tools.ShellGuard, original_shell_guard)
      Application.put_env(:swarmclaw, Swarmclaw.Tools.RequestGuard, original_request_guard)
      :ok = Swarmclaw.Tools.Approval.reset_session()
    end)

    Application.put_env(
      :swarmclaw,
      Swarmclaw.Tools.ShellGuard,
      enabled: true,
      allow_commands: ["echo", "dir"],
      max_length: 512,
      timeout_ms: 2_000,
      max_output_bytes: 2_000
    )

    Application.put_env(
      :swarmclaw,
      Swarmclaw.Tools.Approval,
      mode: :full,
      auto_approve: [],
      always_ask: [],
      prompt_module: Swarmclaw.Tools.Approval.PromptAutoYes
    )

    Application.put_env(
      :swarmclaw,
      Swarmclaw.Tools.RequestGuard,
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

  describe "tool isolation execution" do
    test "executes shell command successfully via isolation layer" do
      # Note: The Executor.execute returns an Async Task struct.
      task = Executor.execute("shell", %{"command" => "echo Output of command"})
      
      # Since we are the process that started the task,
      # we can simply await its result. In an Agent, it would receive a message.
      assert {:ok, result} = Task.await(task)
      assert String.contains?(result, "Output of command")
    end

    test "handles unknown tools predictably" do
      task = Executor.execute("non_existent_tool", %{})
      assert {:error, "Unknown tool: non_existent_tool"} = Task.await(task)
    end

    test "blocks denied tool by policy" do
      Application.put_env(
        :swarmclaw,
        Swarmclaw.Tools.Policy,
        mode: :allow_all,
        deny: ["shell"],
        allow: []
      )

      task = Executor.execute("shell", %{"command" => "echo should_not_run"})
      assert {:error, "Tool disallowed by policy: shell"} = Task.await(task)
    end

    test "allow_list mode only runs explicitly allowed tools" do
      Application.put_env(
        :swarmclaw,
        Swarmclaw.Tools.Policy,
        mode: :allow_list,
        allow: ["request"],
        deny: []
      )

      blocked = Executor.execute("memory_store", %{"agent_id" => "a", "content" => "b"})
      allowed = Executor.execute("request", %{"url" => "https://example.com"})

      assert {:error, "Tool disallowed by policy: memory_store"} = Task.await(blocked)

      allowed_result = Task.await(allowed)
      refute match?({:error, "Tool disallowed by policy: request"}, allowed_result)
    end

    test "approval manager denial blocks execution" do
      Application.put_env(
        :swarmclaw,
        Swarmclaw.Tools.Policy,
        mode: :allow_all,
        deny: [],
        allow: []
      )

      Application.put_env(
        :swarmclaw,
        Swarmclaw.Tools.Approval,
        mode: :supervised,
        auto_approve: [],
        always_ask: ["shell"],
        prompt_module: PromptNo
      )

      :ok = Swarmclaw.Tools.Approval.reset_session()

      task = Executor.execute("shell", %{"command" => "echo blocked"})
      assert {:error, "Tool denied by approval manager: shell"} = Task.await(task)
    end

    test "shell guard blocks dangerous metacharacters" do
      task = Executor.execute("shell", %{"command" => "echo ok; rm -rf /"})
      assert {:error, "Shell rejected: Command contains blocked shell tokens"} = Task.await(task)
    end

    test "shell guard blocks non-allowlisted command" do
      task = Executor.execute("shell", %{"command" => "python --version"})
      assert {:error, "Shell rejected: Command binary not allowed"} = Task.await(task)
    end

    test "request guard blocks localhost/private destination" do
      task = Executor.execute("request", %{"url" => "http://localhost:4000"})
      assert {:error, "Request rejected: URL blocked by request guard"} = Task.await(task)
    end

    test "request guard blocks non-http scheme" do
      task = Executor.execute("request", %{"url" => "file:///etc/passwd"})
      assert {:error, "Request rejected: URL blocked by request guard"} = Task.await(task)
    end

    test "request guard blocks disallowed HTTP method" do
      task = Executor.execute("request", %{"url" => "https://8.8.8.8", "method" => "POST"})
      assert {:error, "Request rejected: HTTP method blocked by request guard"} = Task.await(task)
    end

    test "executor channel option can trigger cli prompt decision" do
      Application.put_env(
        :swarmclaw,
        Swarmclaw.Tools.Policy,
        mode: :allow_all,
        deny: [],
        allow: []
      )

      Application.put_env(
        :swarmclaw,
        Swarmclaw.Tools.Approval,
        mode: :supervised,
        auto_approve: [],
        always_ask: ["shell"],
        prompt_module: Swarmclaw.Tools.Approval.PromptCLI,
        prompt_input_fun: fn _prompt -> "no" end
      )

      :ok = Swarmclaw.Tools.Approval.reset_session()

      task = Executor.execute("shell", %{"command" => "echo blocked by cli"}, channel: "cli")
      assert {:error, "Tool denied by approval manager: shell"} = Task.await(task)
    end

    test "executor respects webhook channel override" do
      Application.put_env(
        :swarmclaw,
        Swarmclaw.Tools.Policy,
        mode: :allow_all,
        deny: [],
        allow: []
      )

      Application.put_env(
        :swarmclaw,
        Swarmclaw.Tools.Approval,
        mode: :full,
        auto_approve: [],
        always_ask: [],
        prompt_module: Swarmclaw.Tools.Approval.PromptAutoYes,
        channel_rules: %{
          "webhook" => [mode: :read_only]
        }
      )

      :ok = Swarmclaw.Tools.Approval.reset_session()

      task = Executor.execute("request", %{"url" => "https://example.com"}, channel: "webhook")
      assert {:error, "Tool denied by approval manager: request"} = Task.await(task)
    end
  end
end
