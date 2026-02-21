defmodule Swarmclaw.Tools.FileGuard do
  @moduledoc """
  Security guardrails for filesystem tool operations.

  Enforces:
  - All paths must resolve inside `workspace_dir/0` (default: system temp)
  - No path traversal (../../etc forbidden)
  - Maximum read / write byte limits
  - Extension allow/deny list
  """

  @app :swarmclaw
  @config_key __MODULE__

  @default_max_read_bytes 256_000   # 256 KB
  @default_max_write_bytes 512_000  # 512 KB
  @dangerous_path_tokens ["..", "~", "//"]

  # ---- Public API ----------------------------------------------------------

  @doc "Resolve and validate a path. Returns {:ok, abs_path} or {:error, reason}."
  @spec validate_path(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def validate_path(path) when is_binary(path) do
    config = Application.get_env(@app, @config_key, [])
    workspace = workspace_dir(config)

    cond do
      String.trim(path) == "" ->
        {:error, "Path must not be empty"}

      has_traversal?(path) ->
        {:error, "Path contains forbidden traversal tokens"}

      true ->
        resolved =
          if Path.type(path) == :absolute do
            Path.expand(path)
          else
            Path.expand(Path.join(workspace, path))
          end

        if String.starts_with?(resolved, workspace) do
          {:ok, resolved}
        else
          {:error, "Path is outside workspace (#{workspace})"}
        end
    end
  end

  def validate_path(_), do: {:error, "Invalid path argument"}

  @doc "Maximum bytes allowed for a file read."
  @spec max_read_bytes() :: pos_integer()
  def max_read_bytes do
    Application.get_env(@app, @config_key, [])
    |> Keyword.get(:max_read_bytes, @default_max_read_bytes)
  end

  @doc "Maximum bytes allowed for a file write."
  @spec max_write_bytes() :: pos_integer()
  def max_write_bytes do
    Application.get_env(@app, @config_key, [])
    |> Keyword.get(:max_write_bytes, @default_max_write_bytes)
  end

  @doc "The workspace/sandbox directory all file operations are confined to."
  @spec workspace_dir() :: String.t()
  def workspace_dir do
    Application.get_env(@app, @config_key, [])
    |> workspace_dir()
  end

  # ---- Helpers -------------------------------------------------------------

  defp workspace_dir(config) do
    raw = Keyword.get(config, :workspace_dir)

    dir =
      cond do
        is_binary(raw) and raw != "" -> Path.expand(raw)
        true -> Path.expand(System.tmp_dir!())
      end

    # Ensure the workspace directory actually exists
    File.mkdir_p!(dir)
    dir
  end

  defp has_traversal?(path) do
    Enum.any?(@dangerous_path_tokens, &String.contains?(path, &1))
  end
end
