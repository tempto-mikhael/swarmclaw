defmodule Swarmclaw.Tools.MCP do
  @moduledoc """
  MCP (Model Context Protocol) client.

  Connects to MCP tool servers (stdio or HTTP/SSE) and exposes their tools
  to swarmclaw agents. Each MCP server is managed as a supervised GenServer
  that maintains a JSON-RPC session.

  Configuration in config.exs:

      config :swarmclaw, Swarmclaw.Tools.MCP,
        servers: %{
          "filesystem" => %{
            command: "npx",
            args: ["-y", "@modelcontextprotocol/server-filesystem", "/tmp/workspace"],
            env: %{}
          },
          "remote" => %{
            url: "http://localhost:8080/mcp",
            headers: %{"Authorization" => "Bearer token"}
          }
        }

  Usage:
      MCP.list_tools("filesystem")
      MCP.call_tool("filesystem", "read_file", %{"path" => "/tmp/workspace/README.md"})
  """
  use GenServer
  require Logger

  @app :swarmclaw
  @config_key __MODULE__
  @jsonrpc_version "2.0"

  # ---- Client API ----------------------------------------------------------

  @doc "Start the MCP manager which spawns connections to configured servers."
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "List tools exposed by a named MCP server."
  @spec list_tools(String.t()) :: {:ok, [map()]} | {:error, term()}
  def list_tools(server_name) do
    GenServer.call(__MODULE__, {:list_tools, server_name}, 15_000)
  end

  @doc "Call a tool on a named MCP server."
  @spec call_tool(String.t(), String.t(), map()) :: {:ok, String.t()} | {:error, term()}
  def call_tool(server_name, tool_name, arguments \\ %{}) do
    GenServer.call(__MODULE__, {:call_tool, server_name, tool_name, arguments}, 30_000)
  end

  @doc "List configured MCP server names."
  @spec server_names() :: [String.t()]
  def server_names do
    GenServer.call(__MODULE__, :server_names)
  end

  # ---- Server Callbacks ----------------------------------------------------

  @impl GenServer
  def init(_opts) do
    servers = configured_servers()

    connections =
      Enum.reduce(servers, %{}, fn {name, config}, acc ->
        case connect_server(name, config) do
          {:ok, conn} ->
            Logger.info("[MCP] connected to server '#{name}'")
            Map.put(acc, name, conn)

          {:error, reason} ->
            Logger.warning("[MCP] failed to connect to '#{name}': #{inspect(reason)}")
            acc
        end
      end)

    {:ok, %{connections: connections, tool_cache: %{}}}
  end

  # Prevent sensitive headers/env from leaking in crash logs
  @impl GenServer
  def format_status(_reason, [_pdict, state]) do
    redacted_conns =
      Map.new(state.connections, fn {name, conn} ->
        redacted = Map.drop(conn, [:headers, :env])
        {name, Map.put(redacted, :headers, "[REDACTED]")}
      end)

    [{:data, [{"State", %{state | connections: redacted_conns}}]}]
  end

  @impl GenServer
  def handle_call(:server_names, _from, state) do
    {:reply, Map.keys(state.connections), state}
  end

  @impl GenServer
  def handle_call({:list_tools, server_name}, _from, state) do
    case Map.get(state.connections, server_name) do
      nil ->
        {:reply, {:error, :server_not_found}, state}

      conn ->
        case rpc_request(conn, "tools/list", %{}) do
          {:ok, %{"tools" => tools}} ->
            # Cache the tool list
            new_cache = Map.put(state.tool_cache, server_name, tools)
            {:reply, {:ok, tools}, %{state | tool_cache: new_cache}}

          {:ok, other} ->
            {:reply, {:ok, Map.get(other, "tools", [])}, state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  @impl GenServer
  def handle_call({:call_tool, server_name, tool_name, arguments}, _from, state) do
    case Map.get(state.connections, server_name) do
      nil ->
        {:reply, {:error, :server_not_found}, state}

      conn ->
        params = %{"name" => tool_name, "arguments" => arguments}

        case rpc_request(conn, "tools/call", params) do
          {:ok, %{"content" => content}} ->
            text = extract_content_text(content)
            {:reply, {:ok, text}, state}

          {:ok, result} ->
            {:reply, {:ok, inspect(result)}, state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  @impl GenServer
  def handle_info({:DOWN, _ref, :process, pid, reason}, state) do
    Logger.warning("[MCP] connection process #{inspect(pid)} down: #{inspect(reason)}")
    # Remove dead connections
    new_conns =
      state.connections
      |> Enum.reject(fn {_name, conn} -> conn.port_or_pid == pid end)
      |> Map.new()

    {:noreply, %{state | connections: new_conns}}
  end

  @impl GenServer
  def handle_info(_msg, state), do: {:noreply, state}

  # ---- Connection Types ----------------------------------------------------

  defp connect_server(name, %{command: cmd} = config) when is_binary(cmd) do
    args = Map.get(config, :args, [])
    env_map = Map.get(config, :env, %{})

    # Convert env map to charlist tuples for Port
    env_list = Enum.map(env_map, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    try do
      port = Port.open({:spawn_executable, find_executable(cmd)}, [
        :binary,
        :exit_status,
        :use_stdio,
        {:args, args},
        {:env, env_list},
        {:line, 1_048_576}
      ])

      conn = %{
        type: :stdio,
        port: port,
        port_or_pid: port,
        name: name,
        request_id: 0,
        pending: %{},
        buffer: ""
      }

      # Send initialize request
      case do_stdio_request(conn, "initialize", %{
             "protocolVersion" => "2024-11-05",
             "capabilities" => %{},
             "clientInfo" => %{"name" => "swarmclaw", "version" => "0.1.0"}
           }) do
        {:ok, _result, conn} ->
          # Send initialized notification
          send_notification(conn, "notifications/initialized", %{})
          {:ok, conn}

        {:error, reason, _conn} ->
          Port.close(port)
          {:error, reason}
      end
    rescue
      e -> {:error, Exception.message(e)}
    end
  end

  defp connect_server(name, %{url: url} = config) when is_binary(url) do
    headers = Map.get(config, :headers, %{})

    conn = %{
      type: :http,
      url: url,
      headers: headers,
      name: name,
      port_or_pid: self(),
      request_id: 0
    }

    # Send initialize via HTTP
    case rpc_request(conn, "initialize", %{
           "protocolVersion" => "2024-11-05",
           "capabilities" => %{},
           "clientInfo" => %{"name" => "swarmclaw", "version" => "0.1.0"}
         }) do
      {:ok, _result} ->
        {:ok, conn}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp connect_server(_name, _config), do: {:error, :invalid_config}

  # ---- JSON-RPC over stdio -------------------------------------------------

  defp do_stdio_request(conn, method, params) do
    id = conn.request_id + 1
    conn = %{conn | request_id: id}

    message = Jason.encode!(%{
      "jsonrpc" => @jsonrpc_version,
      "id" => id,
      "method" => method,
      "params" => params
    })

    Port.command(conn.port, message <> "\n")

    case read_stdio_response(conn.port, id, 15_000) do
      {:ok, result} -> {:ok, result, conn}
      {:error, reason} -> {:error, reason, conn}
    end
  end

  defp read_stdio_response(port, expected_id, timeout) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        case Jason.decode(line) do
          {:ok, %{"id" => ^expected_id, "result" => result}} ->
            {:ok, result}

          {:ok, %{"id" => ^expected_id, "error" => error}} ->
            {:error, error}

          {:ok, _other} ->
            # Not our response (notification, different id) — keep reading
            read_stdio_response(port, expected_id, timeout)

          {:error, _decode_err} ->
            read_stdio_response(port, expected_id, timeout)
        end

      {^port, {:data, {:noeol, _partial}}} ->
        # Partial line — keep reading
        read_stdio_response(port, expected_id, timeout)

      {^port, {:exit_status, code}} ->
        {:error, "MCP server exited with status #{code}"}
    after
      timeout ->
        {:error, :timeout}
    end
  end

  defp send_notification(conn, method, params) do
    message = Jason.encode!(%{
      "jsonrpc" => @jsonrpc_version,
      "method" => method,
      "params" => params
    })

    case conn.type do
      :stdio -> Port.command(conn.port, message <> "\n")
      :http -> :ok  # Notifications not required for HTTP transport
    end
  end

  # ---- JSON-RPC over HTTP --------------------------------------------------

  defp rpc_request(%{type: :http} = conn, method, params) do
    id = conn.request_id + 1

    body = %{
      "jsonrpc" => @jsonrpc_version,
      "id" => id,
      "method" => method,
      "params" => params
    }

    headers =
      conn.headers
      |> Enum.map(fn {k, v} -> {k, v} end)
      |> Kernel.++([{"content-type", "application/json"}])

    case Req.post(conn.url, json: body, headers: headers, receive_timeout: 30_000) do
      {:ok, %{status: 200, body: %{"result" => result}}} ->
        {:ok, result}

      {:ok, %{status: 200, body: %{"error" => error}}} ->
        {:error, error}

      {:ok, %{status: status, body: resp_body}} ->
        {:error, "HTTP #{status}: #{inspect(resp_body)}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp rpc_request(%{type: :stdio} = conn, method, params) do
    case do_stdio_request(conn, method, params) do
      {:ok, result, _conn} -> {:ok, result}
      {:error, reason, _conn} -> {:error, reason}
    end
  end

  # ---- Helpers -------------------------------------------------------------

  defp configured_servers do
    config = Application.get_env(@app, @config_key, [])
    Keyword.get(config, :servers, %{})
  end

  defp extract_content_text(content) when is_list(content) do
    content
    |> Enum.map(fn
      %{"type" => "text", "text" => text} -> text
      other -> inspect(other)
    end)
    |> Enum.join("\n")
  end

  defp extract_content_text(content), do: inspect(content)

  defp find_executable(cmd) do
    case System.find_executable(cmd) do
      nil -> cmd  # Let Port.open fail with a clear error
      path -> path
    end
  end
end
