defmodule Swarmclaw.Tools.FileGuardTest do
  use ExUnit.Case, async: true

  alias Swarmclaw.Tools.FileGuard

  setup do
    # Use a unique sub-directory so we can test "outside workspace" with an
    # absolute path that resolves to the parent temp dir.
    workspace =
      Path.join(System.tmp_dir!(), "zeroclaw_fg_test_#{System.unique_integer([:positive])}")
      |> Path.expand()
    File.mkdir_p!(workspace)

    original = Application.get_env(:swarmclaw, Swarmclaw.Tools.FileGuard)
    Application.put_env(:swarmclaw, Swarmclaw.Tools.FileGuard,
      workspace_dir: workspace,
      max_read_bytes: 1024,
      max_write_bytes: 2048
    )
    on_exit(fn ->
      Application.put_env(:swarmclaw, Swarmclaw.Tools.FileGuard, original)
      File.rm_rf!(workspace)
    end)

    {:ok, workspace: workspace}
  end

  describe "validate_path/1" do
    test "accepts a relative path inside workspace", %{workspace: ws} do
      assert {:ok, resolved} = FileGuard.validate_path("testfile.txt")
      assert String.starts_with?(resolved, ws)
    end

    test "accepts an absolute path inside workspace", %{workspace: ws} do
      abs = Path.join(ws, "nested/file.txt")
      assert {:ok, ^abs} = FileGuard.validate_path(abs)
    end

    test "rejects empty path" do
      assert {:error, msg} = FileGuard.validate_path("")
      assert msg =~ "empty"
    end

    test "rejects path traversal with .." do
      assert {:error, msg} = FileGuard.validate_path("../../etc/passwd")
      assert msg =~ "traversal"
    end

    test "rejects absolute path outside workspace", %{workspace: ws} do
      # Use an absolute path to the *parent* of our workspace sub-dir.
      # That parent is the system temp dir — outside our workspace.
      outside = Path.join(Path.dirname(ws), "outside_evil.txt") |> Path.expand()
      assert {:error, msg} = FileGuard.validate_path(outside)
      assert msg =~ "outside workspace"
    end

    test "rejects non-binary argument" do
      assert {:error, _} = FileGuard.validate_path(123)
    end
  end

  describe "max_read_bytes/0 and max_write_bytes/0" do
    test "returns configured values" do
      assert FileGuard.max_read_bytes() == 1024
      assert FileGuard.max_write_bytes() == 2048
    end
  end

  describe "workspace_dir/0" do
    test "returns the configured workspace" do
      ws = FileGuard.workspace_dir()
      assert is_binary(ws)
      assert File.dir?(ws)
    end
  end
end
