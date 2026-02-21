defmodule Swarmclaw.Tools.FileAndCronToolsTest do
  @moduledoc "Integration tests for file_read, file_write, file_list, and cron tools via Executor."
  use ExUnit.Case, async: false

  alias Swarmclaw.Tools.Executor

  setup do
    workspace =
      Path.join(System.tmp_dir!(), "zeroclaw_ft_test_#{System.unique_integer([:positive])}")
      |> Path.expand()
    File.mkdir_p!(workspace)

    original_fg   = Application.get_env(:swarmclaw, Swarmclaw.Tools.FileGuard)
    original_app  = Application.get_env(:swarmclaw, Swarmclaw.Tools.Approval)
    original_pol  = Application.get_env(:swarmclaw, Swarmclaw.Tools.Policy)

    Application.put_env(:swarmclaw, Swarmclaw.Tools.FileGuard,
      workspace_dir: workspace,
      max_read_bytes: 4096,
      max_write_bytes: 8192
    )

    # Auto-approve all file + cron tools so we don't block on prompts
    Application.put_env(:swarmclaw, Swarmclaw.Tools.Approval,
      mode: :full,
      auto_approve: ["file_read", "file_write", "file_list", "cron"],
      always_ask: [],
      prompt_module: Swarmclaw.Tools.Approval.PromptAutoYes
    )

    Application.put_env(:swarmclaw, Swarmclaw.Tools.Policy,
      mode: :allow_all,
      deny: []
    )

    :ok = Swarmclaw.Tools.Approval.reset_session()

    on_exit(fn ->
      Application.put_env(:swarmclaw, Swarmclaw.Tools.FileGuard, original_fg)
      Application.put_env(:swarmclaw, Swarmclaw.Tools.Approval, original_app)
      Application.put_env(:swarmclaw, Swarmclaw.Tools.Policy, original_pol)
      Swarmclaw.Tools.Approval.reset_session()
      File.rm_rf!(workspace)
    end)

    {:ok, workspace: workspace}
  end

  # ---- file_write ----------------------------------------------------------

  describe "file_write tool" do
    test "writes a file inside the workspace", %{workspace: ws} do
      task = Executor.execute("file_write", %{"path" => "zc_test_write.txt", "content" => "hello beam"})
      assert {:ok, msg} = Task.await(task, 5_000)
      assert msg =~ "Written"
      assert File.read!(Path.join(ws, "zc_test_write.txt")) == "hello beam"
    end

    test "refuses write outside workspace" do
      task = Executor.execute("file_write", %{"path" => "../../etc/hosts", "content" => "bad"})
      assert {:error, msg} = Task.await(task, 5_000)
      assert msg =~ "traversal" or msg =~ "outside"
    end

    test "refuses oversized content" do
      Application.put_env(:swarmclaw, Swarmclaw.Tools.FileGuard,
        workspace_dir: System.tmp_dir!() |> Path.expand(),
        max_write_bytes: 5
      )
      :ok = Swarmclaw.Tools.Approval.reset_session()

      task = Executor.execute("file_write", %{"path" => "zc_big.txt", "content" => String.duplicate("x", 10)})
      assert {:error, msg} = Task.await(task, 5_000)
      assert msg =~ "max write size"
    end
  end

  # ---- file_read -----------------------------------------------------------

  describe "file_read tool" do
    test "reads a previously written file", %{workspace: ws} do
      path = Path.join(ws, "zc_read_test.txt")
      File.write!(path, "beam reads fine")

      task = Executor.execute("file_read", %{"path" => "zc_read_test.txt"})
      assert {:ok, body} = Task.await(task, 5_000)
      assert body == "beam reads fine"
    end

    test "returns error for non-existent file" do
      task = Executor.execute("file_read", %{"path" => "no_such_file_xyz.txt"})
      assert {:error, msg} = Task.await(task, 5_000)
      assert msg =~ "not found" or msg =~ "does not exist" or msg =~ "File not found"
    end

    test "truncates oversized file" do
      Application.put_env(:swarmclaw, Swarmclaw.Tools.FileGuard,
        workspace_dir: System.tmp_dir!() |> Path.expand(),
        max_read_bytes: 10
      )
      :ok = Swarmclaw.Tools.Approval.reset_session()

      ws = System.tmp_dir!() |> Path.expand()
      File.write!(Path.join(ws, "zc_big_read.txt"), String.duplicate("x", 100))
      task = Executor.execute("file_read", %{"path" => "zc_big_read.txt"})
      assert {:ok, body} = Task.await(task, 5_000)
      assert body =~ "[truncated]"
    end
  end

  # ---- file_list -----------------------------------------------------------

  describe "file_list tool" do
    test "lists files in a controlled sub-directory", %{workspace: ws} do
      sub = Path.join(ws, "list_dir")
      File.mkdir_p!(sub)
      File.write!(Path.join(sub, "alpha.txt"), "")
      File.write!(Path.join(sub, "beta.txt"), "")

      task = Executor.execute("file_list", %{"path" => "list_dir"})
      assert {:ok, listing} = Task.await(task, 5_000)
      assert listing =~ "alpha.txt"
      assert listing =~ "beta.txt"
    end

    test "returns error for non-directory" do
      task = Executor.execute("file_list", %{"path" => "non_existent_dir_xyz_abc"})
      assert {:error, _msg} = Task.await(task, 5_000)
    end
  end

  # ---- cron ----------------------------------------------------------------

  describe "cron tool" do
    test "add a recurring job" do
      task = Executor.execute("cron", %{
        "action"        => "add",
        "message"       => "reminder from test",
        "every_seconds" => 3600
      })
      assert {:ok, msg} = Task.await(task, 5_000)
      assert msg =~ "Scheduled job"
      job_id = msg |> String.split() |> List.last()

      # Clean up
      Swarmclaw.Autonomy.Cron.remove_job(job_id)
    end

    test "list jobs reflects newly added job" do
      {:ok, job_id} = Swarmclaw.Autonomy.Cron.add_job(%{
        "message"       => "list test",
        "every_seconds" => 100
      })

      task = Executor.execute("cron", %{"action" => "list"})
      assert {:ok, listing} = Task.await(task, 5_000)
      assert listing =~ job_id

      Swarmclaw.Autonomy.Cron.remove_job(job_id)
    end

    test "remove a job" do
      {:ok, job_id} = Swarmclaw.Autonomy.Cron.add_job(%{
        "message"       => "to remove",
        "every_seconds" => 9999
      })

      task = Executor.execute("cron", %{"action" => "remove", "job_id" => job_id})
      assert {:ok, msg} = Task.await(task, 5_000)
      assert msg =~ "removed"
    end

    test "remove non-existent job returns error" do
      task = Executor.execute("cron", %{"action" => "remove", "job_id" => "deadbeef"})
      assert {:error, msg} = Task.await(task, 5_000)
      assert msg =~ "not found"
    end

    test "add one-time job with future 'at' datetime" do
      future = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.to_iso8601()

      task = Executor.execute("cron", %{
        "action"  => "add",
        "message" => "future reminder",
        "at"      => future
      })
      assert {:ok, msg} = Task.await(task, 5_000)
      assert msg =~ "Scheduled job"
      job_id = msg |> String.split() |> List.last()
      Swarmclaw.Autonomy.Cron.remove_job(job_id)
    end

    test "unknown cron action returns error" do
      task = Executor.execute("cron", %{"action" => "pause"})
      assert {:error, msg} = Task.await(task, 5_000)
      assert msg =~ "Unknown cron action"
    end
  end
end
