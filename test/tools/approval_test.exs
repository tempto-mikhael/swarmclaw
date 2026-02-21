defmodule Swarmclaw.Tools.ApprovalTest do
  use ExUnit.Case, async: false

  alias Swarmclaw.Tools.Approval

  defmodule PromptNo do
    @behaviour Approval.Prompt
    @impl true
    def decide(_tool_name, _payload, _channel), do: :no
  end

  defmodule PromptAlways do
    @behaviour Approval.Prompt
    @impl true
    def decide(_tool_name, _payload, _channel), do: :always
  end

  setup do
    original = Application.get_env(:swarmclaw, Approval)

    on_exit(fn ->
      Application.put_env(:swarmclaw, Approval, original)
      :ok = Approval.reset_session()
    end)

    :ok = Approval.reset_session()
    :ok
  end

  test "full mode auto-approves" do
    Application.put_env(:swarmclaw, Approval,
      mode: :full,
      auto_approve: [],
      always_ask: [],
      prompt_module: PromptNo
    )

    assert :ok = Approval.approve("shell", %{"command" => "echo x"})
  end

  test "read_only mode denies" do
    Application.put_env(:swarmclaw, Approval,
      mode: :read_only,
      auto_approve: [],
      always_ask: [],
      prompt_module: PromptAlways
    )

    assert {:error, :denied} = Approval.approve("request", %{"url" => "https://example.com"})
  end

  test "supervised always decision creates session allowlist" do
    Application.put_env(:swarmclaw, Approval,
      mode: :supervised,
      auto_approve: [],
      always_ask: ["shell"],
      prompt_module: PromptAlways
    )

    assert :ok = Approval.approve("shell", %{"command" => "echo x"})
    assert MapSet.member?(Approval.session_allowlist(), "shell")

    Application.put_env(:swarmclaw, Approval,
      mode: :supervised,
      auto_approve: [],
      always_ask: [],
      prompt_module: PromptNo
    )

    assert :ok = Approval.approve("shell", %{"command" => "echo y"})
  end

  test "records audit entries for each decision" do
    Application.put_env(:swarmclaw, Approval,
      mode: :supervised,
      auto_approve: [],
      always_ask: ["memory_store"],
      prompt_module: PromptNo
    )

    assert {:error, :denied} = Approval.approve("memory_store", %{"agent_id" => "a1", "content" => "entry"}, "test")

    [entry | _] = Approval.audit_log()
    assert entry.tool_name == "memory_store"
    assert entry.decision == :no
    assert entry.channel == "test"
    assert String.contains?(entry.arguments_summary, "agent_id")
  end

  test "persists audit entries to database" do
    Application.put_env(:swarmclaw, Approval,
      mode: :supervised,
      auto_approve: ["memory_store"],
      always_ask: [],
      prompt_module: PromptNo
    )

    assert :ok = Approval.approve("memory_store", %{"agent_id" => "a9", "content" => "persist me"}, "test")

    persisted = Approval.persisted_audit_log(10)

    assert Enum.any?(persisted, fn entry ->
             entry.tool_name == "memory_store" and entry.channel == "test" and entry.decision == :yes
           end)
  end

  test "cli prompt parser maps yes/no/always" do
    alias Swarmclaw.Tools.Approval.PromptCLI

    assert PromptCLI.parse_input("y\n") == :yes
    assert PromptCLI.parse_input("YES") == :yes
    assert PromptCLI.parse_input("a") == :always
    assert PromptCLI.parse_input("always") == :always
    assert PromptCLI.parse_input("n") == :no
    assert PromptCLI.parse_input(nil) == :no
  end

  test "cli prompt module uses injected input function" do
    Application.put_env(:swarmclaw, Approval,
      mode: :supervised,
      auto_approve: [],
      always_ask: ["shell"],
      prompt_module: Swarmclaw.Tools.Approval.PromptCLI,
      prompt_input_fun: fn _prompt -> "always" end
    )

    assert :ok = Approval.approve("shell", %{"command" => "echo injected"}, "cli")
    assert MapSet.member?(Approval.session_allowlist(), "shell")
  end

  test "cli prompt module auto-allows non-cli channels" do
    Application.put_env(:swarmclaw, Approval,
      mode: :supervised,
      auto_approve: [],
      always_ask: ["shell"],
      prompt_module: Swarmclaw.Tools.Approval.PromptCLI,
      prompt_input_fun: fn _prompt -> "no" end
    )

    assert :ok = Approval.approve("shell", %{"command" => "echo noncli"}, "internal")
  end

  test "channel rules can enforce read_only for webhook" do
    Application.put_env(:swarmclaw, Approval,
      mode: :full,
      auto_approve: [],
      always_ask: [],
      prompt_module: Swarmclaw.Tools.Approval.PromptAutoYes,
      channel_rules: %{
        "webhook" => [mode: :read_only]
      }
    )

    assert {:error, :denied} = Approval.approve("request", %{"url" => "https://example.com"}, "webhook")
    assert :ok = Approval.approve("request", %{"url" => "https://example.com"}, "cli")
  end

  test "channel rules can override always_ask and prompt behavior" do
    Application.put_env(:swarmclaw, Approval,
      mode: :full,
      auto_approve: [],
      always_ask: [],
      prompt_module: Swarmclaw.Tools.Approval.PromptAutoYes,
      channel_rules: %{
        "cli" => [
          mode: :supervised,
          always_ask: ["shell"],
          prompt_module: Swarmclaw.Tools.Approval.PromptCLI,
          prompt_input_fun: fn _prompt -> "no" end
        ]
      }
    )

    assert {:error, :denied} = Approval.approve("shell", %{"command" => "echo cli denied"}, "cli")
    assert :ok = Approval.approve("shell", %{"command" => "echo internal allowed"}, "internal")
  end
end