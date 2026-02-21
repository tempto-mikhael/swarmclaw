defmodule Swarmclaw.Tools.Executor do
  @moduledoc """
  Tool Isolation Layer.
  Executes explicitly permitted tools. If they fail or crash,
  only the `Task` dies.
  """
  require Logger

  @doc """
  Executes a tool asynchronously returning a Task reference.
  """
  def execute(tool_name, payload), do: execute(tool_name, payload, [])

  def execute(tool_name, payload, opts) when is_list(opts) do
    supervisor = Keyword.get(opts, :supervisor, Swarmclaw.ToolSupervisor)
    channel = Keyword.get(opts, :channel, "internal")
    correlation_id = Keyword.get(opts, :correlation_id)

    if Swarmclaw.Tools.Policy.allowed?(tool_name) do
      Task.Supervisor.async_nolink(supervisor, fn ->
        case Swarmclaw.Tools.Approval.approve(tool_name, payload, channel, correlation_id: correlation_id) do
          :ok ->
            result = run_tool(tool_name, payload)
            emit_completion(tool_name, channel, correlation_id, result)
            result

          {:error, :denied} ->
            emit_blocked(tool_name, channel, correlation_id, :approval)
            {:error, "Tool denied by approval manager: #{tool_name}"}
        end
      end)
    else
      Task.Supervisor.async_nolink(supervisor, fn ->
        emit_blocked(tool_name, channel, correlation_id, :policy)
        {:error, "Tool disallowed by policy: #{tool_name}"}
      end)
    end
  end

  def execute(tool_name, payload, supervisor) do
    execute(tool_name, payload, supervisor: supervisor)
  end

  # --- Concrete Implementations --- #

  defp run_tool("shell", %{"command" => cmd}) do
    case Swarmclaw.Tools.ShellGuard.validate(cmd) do
      :ok ->
        Logger.warning("Executing Shell tool: #{cmd}")
        {shell, args} = shell_command(cmd)
        timeout_ms = Swarmclaw.Tools.ShellGuard.timeout_ms()
        max_output = Swarmclaw.Tools.ShellGuard.max_output_bytes()

        case run_with_timeout(fn -> System.cmd(shell, args, stderr_to_stdout: true) end, timeout_ms) do
          {:ok, {output, 0}} ->
            {:ok, truncate_output(output, max_output)}

          {:ok, {output, status}} ->
            {:error, "Command failed (status #{status}): #{truncate_output(output, max_output)}"}

          {:error, :timeout} ->
            {:error, "Command timed out after #{timeout_ms}ms"}
        end

      {:error, reason} ->
        {:error, "Shell rejected: #{reason}"}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp run_tool("memory_store", %{"agent_id" => agent_id, "content" => content}) do
    Logger.info("Storing memory for Agent #{agent_id}")
    Swarmclaw.Memory.Manager.store(agent_id, content)
    {:ok, "Memory successfully stored."}
  end

  defp run_tool("memory_recall", %{"agent_id" => agent_id, "query" => query}) do
    Logger.info("Recalling memory for Agent #{agent_id} with query '#{query}'")
    case Swarmclaw.Memory.Manager.retrieve(agent_id, query) do
      {:ok, results} -> 
        encoded = results
                  |> Enum.map(& &1.content)
                  |> Enum.join("\n---\n")
        {:ok, encoded}
      {:error, reason} -> 
        {:error, "Recall failed: #{inspect(reason)}"}
    end
  end

  defp run_tool("request", payload) when is_map(payload) do
    url = Map.get(payload, "url")
    method = Map.get(payload, "method", "GET")

    Logger.info("Executing Request tool: #{url}")
    with :ok <- Swarmclaw.Tools.RequestGuard.validate_method(method),
         :ok <- Swarmclaw.Tools.RequestGuard.validate(url) do
      case request_get(method, url) do
        {:ok, response} ->
          with :ok <-
                 Swarmclaw.Tools.RequestGuard.validate_effective_url(
                   url,
                   response_effective_url(response, url)
                 ),
               :ok <-
                 Swarmclaw.Tools.RequestGuard.validate_headers(
                   Map.get(response, :headers)
                 ),
               :ok <-
                 Swarmclaw.Tools.RequestGuard.validate_content_type(
                   response_content_type(response)
                 ) do
            format_request_response(response)
          else
            {:error, reason} -> {:error, "Request rejected: #{reason}"}
          end

        {:req_error, reason} ->
          {:error, inspect(reason)}
      end
    else
      {:error, reason} -> {:error, "Request rejected: #{reason}"}
    end
  end

  # --- File System Tools --- #

  defp run_tool("web_search", %{"query" => query} = payload) do
    api_key = System.get_env("BRAVE_API_KEY") || ""

    if api_key == "" do
      {:error, "BRAVE_API_KEY not configured"}
    else
      count = Map.get(payload, "count", 5) |> min(10) |> max(1)

      case Req.get("https://api.search.brave.com/res/v1/web/search",
             params: [q: query, count: count],
             headers: [
               {"accept", "application/json"},
               {"x-subscription-token", api_key}
             ],
             receive_timeout: 10_000
           ) do
        {:ok, %{status: 200, body: body}} ->
          results = get_in(body, ["web", "results"]) || []

          if results == [] do
            {:ok, "No results for: #{query}"}
          else
            lines =
              results
              |> Enum.take(count)
              |> Enum.with_index(1)
              |> Enum.map(fn {item, i} ->
                title = Map.get(item, "title", "")
                url = Map.get(item, "url", "")
                desc = Map.get(item, "description", "")
                "#{i}. #{title}\n   #{url}\n   #{desc}"
              end)

            {:ok, "Results for: #{query}\n\n" <> Enum.join(lines, "\n")}
          end

        {:ok, %{status: status}} ->
          {:error, "Search API returned #{status}"}

        {:error, reason} ->
          {:error, "Search request failed: #{inspect(reason)}"}
      end
    end
  end

  defp run_tool("web_fetch", %{"url" => url} = payload) do
    max_chars = Map.get(payload, "max_chars", 50_000)

    with :ok <- Swarmclaw.Tools.RequestGuard.validate(url) do
      case Req.get(url,
             headers: [{"user-agent", "Mozilla/5.0 (compatible; Swarmclaw/0.1)"}],
             receive_timeout: 15_000,
             max_redirects: 5
           ) do
        {:ok, %{status: 200, body: body}} when is_binary(body) ->
          text = strip_html(body)
          truncated = if String.length(text) > max_chars, do: String.slice(text, 0, max_chars) <> "\n[truncated]", else: text
          {:ok, truncated}

        {:ok, %{status: 200, body: body}} ->
          {:ok, inspect(body) |> String.slice(0, max_chars)}

        {:ok, %{status: status}} ->
          {:error, "Fetch returned HTTP #{status}"}

        {:error, reason} ->
          {:error, "Fetch failed: #{inspect(reason)}"}
      end
    else
      {:error, reason} -> {:error, "URL rejected: #{reason}"}
    end
  end

  defp run_tool("spawn", %{"task" => task} = payload) do
    label = Map.get(payload, "label", "subagent")
    agent_id = Map.get(payload, "origin_agent", "default")

    case Swarmclaw.Agent.Subagent.spawn(task, label: label, parent_agent: agent_id) do
      {:ok, sub_id} -> {:ok, "Subagent #{sub_id} spawned for task: #{label}"}
      {:error, reason} -> {:error, "Spawn failed: #{inspect(reason)}"}
    end
  end

  defp run_tool("mcp_call", %{"server" => server, "tool" => tool_name} = payload) do
    args = Map.get(payload, "arguments", %{})

    case Swarmclaw.Tools.MCP.call_tool(server, tool_name, args) do
      {:ok, result_text} -> {:ok, result_text}
      {:error, reason}   -> {:error, "MCP call failed: #{inspect(reason)}"}
    end
  end

  defp run_tool("mcp_list", %{"server" => server}) do
    case Swarmclaw.Tools.MCP.list_tools(server) do
      {:ok, tools} ->
        lines = Enum.map(tools, fn t -> "#{t["name"]}: #{t["description"] || ""}" end)
        {:ok, Enum.join(lines, "\n")}

      {:error, reason} ->
        {:error, "MCP list failed: #{inspect(reason)}"}
    end
  end

  defp run_tool("file_read", %{"path" => path}) do
    with {:ok, abs_path} <- Swarmclaw.Tools.FileGuard.validate_path(path),
         true <- File.exists?(abs_path) || {:error, "File not found: #{path}"},
         true <- File.regular?(abs_path) || {:error, "Not a regular file: #{path}"} do
      max = Swarmclaw.Tools.FileGuard.max_read_bytes()

      case File.read(abs_path) do
        {:ok, content} ->
          body = if byte_size(content) > max, do: binary_part(content, 0, max) <> "\n[truncated]", else: content
          {:ok, body}

        {:error, reason} ->
          {:error, "Cannot read file: #{:file.format_error(reason)}"}
      end
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_tool("file_write", %{"path" => path, "content" => content}) when is_binary(content) do
    max = Swarmclaw.Tools.FileGuard.max_write_bytes()

    if byte_size(content) > max do
      {:error, "Content exceeds max write size (#{max} bytes)"}
    else
      with {:ok, abs_path} <- Swarmclaw.Tools.FileGuard.validate_path(path) do
        abs_path |> Path.dirname() |> File.mkdir_p!()

        case File.write(abs_path, content) do
          :ok    -> {:ok, "Written #{byte_size(content)} bytes to #{path}"}
          {:error, reason} -> {:error, "Write failed: #{:file.format_error(reason)}"}
        end
      end
    end
  end

  defp run_tool("file_list", payload) do
    dir = Map.get(payload, "path", ".")

    with {:ok, abs_path} <- Swarmclaw.Tools.FileGuard.validate_path(dir) do
      if File.dir?(abs_path) do
        case File.ls(abs_path) do
          {:ok, entries} ->
            listing =
              entries
              |> Enum.sort()
              |> Enum.map(fn name ->
                full = Path.join(abs_path, name)
                type = if File.dir?(full), do: "dir", else: "file"
                "#{type}  #{name}"
              end)
              |> Enum.join("\n")

            {:ok, listing}

          {:error, reason} ->
            {:error, "Cannot list directory: #{:file.format_error(reason)}"}
        end
      else
        {:error, "Not a directory: #{dir}"}
      end
    end
  end

  # --- Cron Tool --- #

  defp run_tool("cron", %{"action" => "add"} = payload) do
    case Swarmclaw.Autonomy.Cron.add_job(payload) do
      {:ok, job_id}    -> {:ok, "Scheduled job #{job_id}"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_tool("cron", %{"action" => "list"}) do
    jobs = Swarmclaw.Autonomy.Cron.list_jobs()

    if jobs == [] do
      {:ok, "No scheduled jobs."}
    else
      rows =
        jobs
        |> Enum.map(fn j -> "#{j.id}  #{j.schedule}  #{j.message}" end)
        |> Enum.join("\n")

      {:ok, rows}
    end
  end

  defp run_tool("cron", %{"action" => "remove", "job_id" => job_id}) do
    case Swarmclaw.Autonomy.Cron.remove_job(job_id) do
      :ok              -> {:ok, "Job #{job_id} removed."}
      {:error, :not_found} -> {:error, "Job not found: #{job_id}"}
    end
  end

  defp run_tool("cron", %{"action" => action}) do
    {:error, "Unknown cron action: #{action}. Use add, list, or remove."}
  end

  defp run_tool(name, _) do
    Logger.warning("Unknown tool invoked: #{name}")
    {:error, "Unknown tool: #{name}"}
  end

  defp shell_command(cmd) do
    case :os.type() do
      {:win32, _} -> {"cmd", ["/c", cmd]}
      _ -> {"sh", ["-c", cmd]}
    end
  end

  defp emit_completion(tool_name, channel, correlation_id, result) do
    status = if match?({:ok, _}, result), do: :ok, else: :error

    :telemetry.execute(
      [:swarmclaw, :tool, :execution_completed],
      %{count: 1},
      %{tool_name: tool_name, channel: channel, status: status, correlation_id: correlation_id}
    )
  end

  defp emit_blocked(tool_name, channel, correlation_id, reason) do
    :telemetry.execute(
      [:swarmclaw, :tool, :execution_blocked],
      %{count: 1},
      %{tool_name: tool_name, channel: channel, reason: reason, correlation_id: correlation_id}
    )
  end

  defp truncate_output(output, max_output) when is_binary(output) do
    if byte_size(output) > max_output do
      String.slice(output, 0, max_output)
    else
      output
    end
  end

  defp truncate_output(output, _max_output), do: inspect(output)

  defp request_get(method, url) do
    redirect_opt =
      if Swarmclaw.Tools.RequestGuard.allow_redirects?() do
        [max_redirects: Swarmclaw.Tools.RequestGuard.max_redirects()]
      else
        false
      end

    request_method =
      method
      |> to_string()
      |> String.trim()
      |> String.downcase()
      |> String.to_atom()

    case Req.request(
           method: request_method,
           url: url,
           receive_timeout: Swarmclaw.Tools.RequestGuard.timeout_ms(),
           headers: [{"user-agent", Swarmclaw.Tools.RequestGuard.user_agent()}],
           redirect: redirect_opt
         ) do
      {:ok, response} -> {:ok, response}
      {:error, reason} -> {:req_error, reason}
    end
  end

  defp format_request_response(%{status: status, body: body}) do
    truncated =
      if is_binary(body),
        do: String.slice(body, 0, Swarmclaw.Tools.RequestGuard.max_body_bytes()),
        else: inspect(body)

    if status == 200 do
      {:ok, "HTTP 200: #{truncated}"}
    else
      {:error, "HTTP #{status}: #{truncated}"}
    end
  end

  defp response_content_type(%{headers: headers}) when is_list(headers) do
    headers
    |> Enum.find_value(fn
      {name, value} when is_binary(name) and is_binary(value) ->
        if String.downcase(name) == "content-type", do: value, else: nil

      _ ->
        nil
    end)
  end

  defp response_content_type(%{headers: headers}) when is_map(headers) do
    Map.get(headers, "content-type") || Map.get(headers, "Content-Type")
  end

  defp response_content_type(_), do: nil

  defp response_effective_url(%{request: %{url: %URI{} = uri}}, _fallback), do: URI.to_string(uri)
  defp response_effective_url(%{url: %URI{} = uri}, _fallback), do: URI.to_string(uri)

  defp response_effective_url(%{request: %{url: url}}, _fallback) when is_binary(url), do: url
  defp response_effective_url(%{url: url}, _fallback) when is_binary(url), do: url

  defp response_effective_url(_response, fallback), do: fallback

  defp run_with_timeout(fun, timeout_ms) do
    task = Task.async(fun)

    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> {:ok, result}
      nil -> {:error, :timeout}
    end
  end

  # --- HTML stripping for web_fetch --- #

  defp strip_html(html) when is_binary(html) do
    html
    |> String.replace(~r/<script[\s\S]*?<\/script>/i, "")
    |> String.replace(~r/<style[\s\S]*?<\/style>/i, "")
    |> String.replace(~r/<[^>]+>/, "")
    |> decode_html_entities()
    |> String.replace(~r/[ \t]+/, " ")
    |> String.replace(~r/\n{3,}/, "\n\n")
    |> String.trim()
  end

  @html_entities %{
    "&amp;" => "&", "&lt;" => "<", "&gt;" => ">",
    "&quot;" => "\"", "&#39;" => "'", "&apos;" => "'",
    "&nbsp;" => " ", "&mdash;" => "—", "&ndash;" => "–",
    "&hellip;" => "…", "&copy;" => "©", "&reg;" => "®"
  }

  defp decode_html_entities(text) do
    # Decode named entities
    text = Enum.reduce(@html_entities, text, fn {entity, char}, acc ->
      String.replace(acc, entity, char)
    end)

    # Decode numeric entities: &#123; or &#x1F;
    text
    |> String.replace(~r/&#(\d+);/, fn _, code ->
      case Integer.parse(code) do
        {n, ""} when n > 0 and n < 0x110000 -> <<n::utf8>>
        _ -> "&##{code};"
      end
    end)
    |> String.replace(~r/&#x([0-9a-fA-F]+);/, fn _, hex ->
      case Integer.parse(hex, 16) do
        {n, ""} when n > 0 and n < 0x110000 -> <<n::utf8>>
        _ -> "&#x#{hex};"
      end
    end)
  end
end
