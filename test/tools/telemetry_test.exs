defmodule Swarmclaw.Tools.TelemetryTest do
  use ExUnit.Case, async: false

  alias Swarmclaw.Tools.Approval
  alias Swarmclaw.Tools.Executor

  setup do
    handler_prefix = "telemetry-test-#{System.unique_integer([:positive])}"

    original_policy = Application.get_env(:swarmclaw, Swarmclaw.Tools.Policy)
    original_approval = Application.get_env(:swarmclaw, Approval)

    on_exit(fn ->
      Application.put_env(:swarmclaw, Swarmclaw.Tools.Policy, original_policy)
      Application.put_env(:swarmclaw, Approval, original_approval)
      :ok = Approval.reset_session()

      :telemetry.detach("#{handler_prefix}-approval")
      :telemetry.detach("#{handler_prefix}-tool-completed")
      :telemetry.detach("#{handler_prefix}-tool-blocked")
    end)

    :telemetry.attach(
      "#{handler_prefix}-approval",
      [:swarmclaw, :approval, :decision],
      fn event, measurements, metadata, pid ->
        send(pid, {:telemetry_event, event, measurements, metadata})
      end,
      self()
    )

    :telemetry.attach(
      "#{handler_prefix}-tool-completed",
      [:swarmclaw, :tool, :execution_completed],
      fn event, measurements, metadata, pid ->
        send(pid, {:telemetry_event, event, measurements, metadata})
      end,
      self()
    )

    :telemetry.attach(
      "#{handler_prefix}-tool-blocked",
      [:swarmclaw, :tool, :execution_blocked],
      fn event, measurements, metadata, pid ->
        send(pid, {:telemetry_event, event, measurements, metadata})
      end,
      self()
    )

    Application.put_env(:swarmclaw, Swarmclaw.Tools.Policy,
      mode: :allow_all,
      allow: [],
      deny: []
    )

    Application.put_env(:swarmclaw, Approval,
      mode: :full,
      auto_approve: [],
      always_ask: [],
      prompt_module: Approval.PromptAutoYes,
      channel_rules: %{}
    )

    :ok = Approval.reset_session()

    :ok
  end

  test "emits approval decision telemetry" do
    assert :ok = Approval.approve("request", %{"url" => "https://example.com"}, "internal", correlation_id: "corr-1")

    assert_receive {:telemetry_event, [:swarmclaw, :approval, :decision], %{count: 1}, metadata}
    assert metadata.tool_name == "request"
    assert metadata.decision == :yes
    assert metadata.channel == "internal"
    assert metadata.correlation_id == "corr-1"
  end

  test "emits tool completion telemetry" do
    task = Executor.execute("non_existent_tool", %{}, channel: "internal", correlation_id: "corr-2")
    assert {:error, _} = Task.await(task)

    assert_receive {:telemetry_event, [:swarmclaw, :tool, :execution_completed], %{count: 1}, metadata}
    assert metadata.tool_name == "non_existent_tool"
    assert metadata.channel == "internal"
    assert metadata.status == :error
    assert metadata.correlation_id == "corr-2"
  end

  test "emits tool blocked telemetry when policy denies" do
    Application.put_env(:swarmclaw, Swarmclaw.Tools.Policy,
      mode: :allow_all,
      allow: [],
      deny: ["shell"]
    )

    task = Executor.execute("shell", %{"command" => "echo blocked"}, channel: "webhook", correlation_id: "corr-3")
    assert {:error, "Tool disallowed by policy: shell"} = Task.await(task)

    assert_receive {:telemetry_event, [:swarmclaw, :tool, :execution_blocked], %{count: 1}, metadata}
    assert metadata.tool_name == "shell"
    assert metadata.channel == "webhook"
    assert metadata.reason == :policy
    assert metadata.correlation_id == "corr-3"
  end
end
