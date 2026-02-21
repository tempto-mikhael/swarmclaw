defmodule Swarmclaw.Tools.Registry do
  @moduledoc """
  Central tool registry — knows every tool available and exports their definitions
  in OpenAI function-calling schema format for provider integration.

  This is the swarmclaw equivalent of nanobot's ToolRegistry.
  """

  @doc """
  Returns all registered tool definitions in OpenAI function-calling schema.

  Each entry:
      %{
        "type" => "function",
        "function" => %{
          "name" => "shell",
          "description" => "...",
          "parameters" => %{...json schema...}
        }
      }
  """
  def definitions do
    builtin_tools() ++ mcp_tools()
  end

  @doc "List just the tool names."
  def tool_names do
    Enum.map(definitions(), fn t -> get_in(t, ["function", "name"]) end)
  end

  @doc "Look up a single tool definition by name."
  def get(name) do
    Enum.find(definitions(), fn t -> get_in(t, ["function", "name"]) == name end)
  end

  # ---- Built-in Tool Definitions -------------------------------------------

  defp builtin_tools do
    [
      fn_def("shell", "Execute a shell command (sandboxed).", %{
        "type" => "object",
        "properties" => %{
          "command" => %{"type" => "string", "description" => "The shell command to run"}
        },
        "required" => ["command"]
      }),

      fn_def("request", "Make an HTTP request and return the response.", %{
        "type" => "object",
        "properties" => %{
          "url" => %{"type" => "string", "description" => "The URL to request"},
          "method" => %{"type" => "string", "enum" => ["GET", "POST", "PUT", "DELETE"], "description" => "HTTP method"}
        },
        "required" => ["url"]
      }),

      fn_def("file_read", "Read contents of a file in the workspace.", %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string", "description" => "File path (relative to workspace or absolute)"}
        },
        "required" => ["path"]
      }),

      fn_def("file_write", "Write content to a file. Creates parent directories.", %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string", "description" => "File path to write to"},
          "content" => %{"type" => "string", "description" => "Content to write"}
        },
        "required" => ["path", "content"]
      }),

      fn_def("file_list", "List files and directories at the given path.", %{
        "type" => "object",
        "properties" => %{
          "path" => %{"type" => "string", "description" => "Directory path (default: workspace root)"}
        },
        "required" => []
      }),

      fn_def("web_search", "Search the web via Brave Search API.", %{
        "type" => "object",
        "properties" => %{
          "query" => %{"type" => "string", "description" => "Search query"},
          "count" => %{"type" => "integer", "description" => "Number of results (1-10)", "minimum" => 1, "maximum" => 10}
        },
        "required" => ["query"]
      }),

      fn_def("web_fetch", "Fetch a URL and extract readable text content.", %{
        "type" => "object",
        "properties" => %{
          "url" => %{"type" => "string", "description" => "URL to fetch"},
          "max_chars" => %{"type" => "integer", "description" => "Maximum characters to return", "minimum" => 100}
        },
        "required" => ["url"]
      }),

      fn_def("memory_store", "Store a piece of information in agent memory.", %{
        "type" => "object",
        "properties" => %{
          "agent_id" => %{"type" => "string", "description" => "Agent to store memory for"},
          "content" => %{"type" => "string", "description" => "Content to remember"}
        },
        "required" => ["agent_id", "content"]
      }),

      fn_def("memory_recall", "Recall stored memories matching a query.", %{
        "type" => "object",
        "properties" => %{
          "agent_id" => %{"type" => "string", "description" => "Agent to recall for"},
          "query" => %{"type" => "string", "description" => "Search query for memories"}
        },
        "required" => ["agent_id", "query"]
      }),

      fn_def("cron", "Schedule reminders and recurring tasks.", %{
        "type" => "object",
        "properties" => %{
          "action" => %{"type" => "string", "enum" => ["add", "list", "remove"], "description" => "Action to perform"},
          "message" => %{"type" => "string", "description" => "Reminder or task message (for add)"},
          "every_seconds" => %{"type" => "integer", "description" => "Interval in seconds for recurring tasks"},
          "cron_expr" => %{"type" => "string", "description" => "Cron expression (e.g. '0 9 * * *')"},
          "tz" => %{"type" => "string", "description" => "IANA timezone (e.g. 'America/New_York')"},
          "at" => %{"type" => "string", "description" => "ISO datetime for one-time execution"},
          "job_id" => %{"type" => "string", "description" => "Job ID (for remove)"}
        },
        "required" => ["action"]
      }),

      fn_def("spawn", "Spawn a subagent for background task execution.", %{
        "type" => "object",
        "properties" => %{
          "task" => %{"type" => "string", "description" => "The task for the subagent to complete"},
          "label" => %{"type" => "string", "description" => "Short label for the task"}
        },
        "required" => ["task"]
      }),

      fn_def("mcp_call", "Call a tool on a connected MCP server.", %{
        "type" => "object",
        "properties" => %{
          "server" => %{"type" => "string", "description" => "MCP server name"},
          "tool" => %{"type" => "string", "description" => "Tool name on that server"},
          "arguments" => %{"type" => "object", "description" => "Arguments to pass to the tool"}
        },
        "required" => ["server", "tool"]
      }),

      fn_def("mcp_list", "List available tools on a connected MCP server.", %{
        "type" => "object",
        "properties" => %{
          "server" => %{"type" => "string", "description" => "MCP server name"}
        },
        "required" => ["server"]
      })
    ]
  end

  # ---- MCP Dynamic Tools --------------------------------------------------

  defp mcp_tools do
    # Attempt to list MCP tools from connected servers
    try do
      servers = Swarmclaw.Tools.MCP.server_names()

      Enum.flat_map(servers, fn server ->
        case Swarmclaw.Tools.MCP.list_tools(server) do
          {:ok, tools} ->
            Enum.map(tools, fn t ->
              fn_def(
                "mcp_#{server}_#{t["name"]}",
                t["description"] || t["name"],
                t["inputSchema"] || %{"type" => "object", "properties" => %{}}
              )
            end)

          _ ->
            []
        end
      end)
    rescue
      _ -> []
    catch
      :exit, _ -> []
    end
  end

  # ---- Schema Helper -------------------------------------------------------

  defp fn_def(name, description, parameters) do
    %{
      "type" => "function",
      "function" => %{
        "name" => name,
        "description" => description,
        "parameters" => parameters
      }
    }
  end
end
