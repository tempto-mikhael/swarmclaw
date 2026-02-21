defmodule Swarmclaw.Gateway.Endpoint do
  @moduledoc """
  Plug application that acts as the entrypoint for Webhook/HTTP traffic.
  Translates external requests (e.g. from Telegram/Discord) into internal
  GenServer messages casted to Agent processes.
  """
  use Plug.Router
  require Logger

  plug :match
  plug :dispatch

  # ---- Channel webhook routes -----------------------------------------------

  # GET /channels/:channel/webhook — used by WhatsApp hub verification and Slack URL verification
  get "/channels/:channel_name/webhook" do
    hub_mode = conn.params["hub.mode"]
    hub_challenge = conn.params["hub.challenge"]
    hub_verify = conn.params["hub.verify_token"]

    cond do
      hub_mode == "subscribe" and is_binary(hub_challenge) ->
        # WhatsApp / Meta webhook verification
        state = channel_verify_token(channel_name)
        if state == hub_verify or state == nil do
          send_resp(conn, 200, hub_challenge)
        else
          send_resp(conn, 403, "Forbidden")
        end

      true ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Jason.encode!(%{channel: channel_name, status: "ok"}))
    end
  end

  # POST /channels/:channel/webhook — inbound events from all platforms
  post "/channels/:channel_name/webhook" do
    {:ok, raw_body, conn} = read_body(conn)
    content_type = get_req_header(conn, "content-type") |> List.first() || ""

    payload =
      cond do
        String.contains?(content_type, "application/json") ->
          case Jason.decode(raw_body) do
            {:ok, map} -> map
            _ -> %{}
          end

        String.contains?(content_type, "application/x-www-form-urlencoded") ->
          URI.decode_query(raw_body)

        true ->
          %{"raw" => raw_body}
      end

    Logger.info("Channel webhook inbound: #{channel_name}")

    case Swarmclaw.Channel.Router.handle_inbound(channel_name, payload) do
      :ok ->
        # Slack URL verification: echo the challenge synchronously
        challenge = Map.get(payload, "challenge")
        if challenge do
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(%{challenge: challenge}))
        else
          send_resp(conn, 200, "OK")
        end

      {:error, :channel_not_found} ->
        send_resp(conn, 404, Jason.encode!(%{error: "channel not registered: #{channel_name}"}))
    end
  end

  # GET /channels — list all active channel names
  get "/channels" do
    active = Swarmclaw.Channel.Router.active_channels()
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{channels: active}))
  end

  # ---- Channel Configuration API -------------------------------------------
  get "/api/channels" do
    cfg = Application.get_env(:swarmclaw, :channels, [])

    active_channels =
      Swarmclaw.Channel.Router.active_channels()
      |> Enum.map(&to_string/1)
      |> MapSet.new()

    channels =
      ["telegram", "whatsapp", "discord"]
      |> Enum.map(fn channel_name ->
        channel_atom = String.to_atom(channel_name)
        opts = Keyword.get(cfg, channel_atom, [])

        %{
          name: channel_name,
          enabled: Keyword.get(opts, :enabled, false),
          active: MapSet.member?(active_channels, channel_name),
          default_agent: Keyword.get(opts, :default_agent, "default"),
          webhook_path: "/channels/#{channel_name}/webhook",
          credentials_present: channel_credentials_present?(channel_name, opts),
          required_env: channel_required_env(channel_name)
        }
      end)

    send_json(conn, 200, %{channels: channels})
  end

  get "/api/tunnel" do
    case read_tunnel_url() do
      {:ok, url} ->
        send_json(conn, 200, %{status: "connected", url: url})

      _ ->
        send_json(conn, 200, %{status: "disconnected"})
    end
  end

  # ---- Root redirect --------------------------------------------------------
  get "/" do
    conn
    |> put_resp_header("location", "/swarm")
    |> send_resp(302, "")
  end

  # ---- Agent Management API -------------------------------------------------

  get "/api/agents" do
    agents =
      Registry.select(Swarmclaw.Registry, [{{:"$1", :"$2", :"$3"}, [], [{{:"$1", :"$2"}}]}])
      |> Enum.filter(fn {{:agent, _id}, _pid} -> true; _ -> false end)
      |> Enum.map(fn {{:agent, id}, pid} ->
        state =
          try do
            GenServer.call(pid, :get_state, 2000)
          catch
            _, _ -> %{id: id}
          end

        %{
          id: id,
          provider: inspect(Map.get(state, :provider, "unknown")),
          history_length: length(Map.get(state, :history, [])),
          last_channel: Map.get(state, :last_channel, "internal"),
          system_prompt: String.slice(Map.get(state, :system_prompt, ""), 0, 200),
          active_tasks: map_size(Map.get(state, :active_tasks, %{}))
        }
      end)

    send_json(conn, 200, %{agents: agents})
  end

  post "/api/agents" do
    {:ok, body, conn} = read_body(conn)

    with {:ok, payload} <- Jason.decode(body),
         id when is_binary(id) and id != "" <- Map.get(payload, "id", ""),
         provider_name <- Map.get(payload, "provider", "gemini"),
         system_prompt <- Map.get(payload, "system_prompt", "You are a helpful autonomous agent."),
         model <- Map.get(payload, "model") do
      provider_mod = resolve_provider(provider_name)
      provider_options = if model, do: [model: model], else: []

      case DynamicSupervisor.start_child(
             Swarmclaw.AgentSupervisor,
             {Swarmclaw.Agent, id: id, provider: provider_mod, system_prompt: system_prompt, provider_options: provider_options}
           ) do
        {:ok, _pid} ->
          # Persist agent to DB for restart recovery
          Swarmclaw.Agent.Store.save_agent(id, %{
            provider: Swarmclaw.Agent.Store.provider_to_name(provider_mod),
            model: model,
            system_prompt: system_prompt,
            history: "[]",
            active: true
          })
          send_json(conn, 201, %{status: "created", agent_id: id, provider: provider_name, model: model})

        {:error, {:already_started, _}} ->
          send_json(conn, 409, %{error: "Agent '#{id}' already exists"})

        {:error, reason} ->
          send_json(conn, 500, %{error: inspect(reason)})
      end
    else
      _ -> send_json(conn, 400, %{error: "Missing or invalid 'id'"})
    end
  end

  get "/api/agents/:id" do
    case Registry.lookup(Swarmclaw.Registry, {:agent, id}) do
      [{pid, _}] ->
        state =
          try do
            GenServer.call(pid, :get_state, 3000)
          catch
            _, _ -> %{id: id}
          end

        history =
          Map.get(state, :history, [])
          |> Enum.map(fn
            {:user, msg} -> %{role: "user", content: msg}
            {:assistant, msg} -> %{role: "assistant", content: msg}
            other -> %{role: "system", content: inspect(other)}
          end)

        send_json(conn, 200, %{
          id: id,
          provider: inspect(Map.get(state, :provider, "unknown")),
          history: history,
          last_channel: Map.get(state, :last_channel),
          active_tasks: map_size(Map.get(state, :active_tasks, %{}))
        })

      [] ->
        send_json(conn, 404, %{error: "Agent not found"})
    end
  end

  post "/api/agents/:id/chat" do
    {:ok, body, conn} = read_body(conn)

    with {:ok, payload} <- Jason.decode(body),
         message when is_binary(message) and message != "" <- Map.get(payload, "message", "") do
      case Registry.lookup(Swarmclaw.Registry, {:agent, id}) do
        [{_pid, _}] ->
          Swarmclaw.Agent.send_message(id, message, "web", %{correlation_id: "web-#{System.unique_integer([:positive])}"})
          send_json(conn, 200, %{status: "sent", agent_id: id})

        [] ->
          send_json(conn, 404, %{error: "Agent not found"})
      end
    else
      _ -> send_json(conn, 400, %{error: "Missing 'message'"})
    end
  end

  delete "/api/agents/:id" do
    case Registry.lookup(Swarmclaw.Registry, {:agent, id}) do
      [{pid, _}] ->
        DynamicSupervisor.terminate_child(Swarmclaw.AgentSupervisor, pid)
        Swarmclaw.Agent.Store.mark_deleted(id)
        send_json(conn, 200, %{status: "terminated", agent_id: id})

      [] ->
        send_json(conn, 404, %{error: "Agent not found"})
    end
  end

  # ---- System status -------------------------------------------------------

  get "/api/status" do
    agent_count =
      Registry.select(Swarmclaw.Registry, [{{:"$1", :"$2", :"$3"}, [], [:"$1"]}])
      |> Enum.count(fn {:agent, _} -> true; _ -> false end)

    tools = Swarmclaw.Tools.Registry.definitions()
    channels = Swarmclaw.Channel.Router.active_channels()

    memory_mb =
      :erlang.memory(:total)
      |> div(1024 * 1024)

    send_json(conn, 200, %{
      status: "online",
      uptime_seconds: div(System.monotonic_time(:millisecond), 1000),
      agents_active: agent_count,
      tools_available: length(tools),
      channels_active: length(channels),
      memory_mb: memory_mb,
      beam_schedulers: System.schedulers_online(),
      otp_release: to_string(:erlang.system_info(:otp_release))
    })
  end

  # ---- Tool Registry -------------------------------------------------------

  get "/tools" do
    tools = Swarmclaw.Tools.Registry.definitions()

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{tools: tools, count: length(tools)}))
  end

  # ---- MCP Server Status ---------------------------------------------------

  get "/mcp/servers" do
    servers =
      try do
        Swarmclaw.Tools.MCP.server_names()
      rescue
        _ -> []
      catch
        :exit, _ -> []
      end

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{servers: servers}))
  end

  # ---- Legacy per-agent webhook (kept for backward compat) ------------------

  # Public API to receive external chatter
  post "/webhook/:agent_id" do
    {:ok, body, conn} = read_body(conn)
    case Swarmclaw.Gateway.Signature.verify(conn, body) do
      :ok ->
        parsed = Swarmclaw.Gateway.PayloadParser.parse(body)
        correlation_id = correlation_id(conn, parsed.payload)
        Logger.info("Received Webhook on Gateway for Agent #{agent_id}")

        case send_to_agent(agent_id, parsed.message, parsed.channel, correlation_id) do
          :ok ->
            conn
            |> put_resp_header("x-correlation-id", correlation_id)
            |> send_resp(200, "Accepted")

          :error ->
            conn
            |> put_resp_header("x-correlation-id", correlation_id)
            |> send_resp(404, "Agent not found")
        end

      {:error, :unauthorized} ->
        send_resp(conn, 401, "Unauthorized")
    end
  end

  get "/approval/audit" do
    limit =
      conn.params
      |> Map.get("limit", "50")
      |> parse_limit()

    entries =
      Swarmclaw.Tools.Approval.persisted_audit_log(limit)
      |> Enum.map(fn entry ->
        %{
          timestamp: format_timestamp(entry.timestamp),
          tool_name: entry.tool_name,
          arguments_summary: entry.arguments_summary,
          arguments: entry.arguments,
          decision: to_string(entry.decision),
          channel: entry.channel,
          correlation_id: entry.correlation_id
        }
      end)

    body = Jason.encode!(%{entries: entries})

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, body)
  end

  get "/approval/session" do
    allowlist =
      Swarmclaw.Tools.Approval.session_allowlist()
      |> MapSet.to_list()
      |> Enum.sort()

    body = Jason.encode!(%{allowlist: allowlist})

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, body)
  end

  get "/swarm" do
    conn
    |> put_resp_content_type("text/html")
    |> send_resp(200, swarm_html())
  end

  post "/swarm/run" do
    {:ok, body, conn} = read_body(conn)

    with {:ok, payload} <- Jason.decode(body),
         agent_ids when is_list(agent_ids) <- Map.get(payload, "agent_ids", []),
         prompt when is_binary(prompt) <- Map.get(payload, "prompt", ""),
         true <- String.trim(prompt) != "",
         share_results <- Map.get(payload, "share_results", true),
         contexts <- merge_contexts(payload),
         {:ok, run_id} <-
           Swarmclaw.SwarmCoordinator.run(agent_ids, prompt,
             share_results: share_results,
             contexts: contexts
           ) do
      send_json(conn, 200, %{status: "ok", run_id: run_id})
    else
      {:error, :no_agents} -> send_json(conn, 400, %{error: "No agent_ids provided"})
      {:error, reason} -> send_json(conn, 400, %{error: inspect(reason)})
      _ -> send_json(conn, 400, %{error: "Invalid payload"})
    end
  end

  get "/swarm/runs" do
    limit =
      conn.params
      |> Map.get("limit", "20")
      |> parse_limit()

    runs = Swarmclaw.SwarmCoordinator.list_runs(limit)
    send_json(conn, 200, %{runs: runs})
  end

  get "/swarm/runs/:run_id" do
    case Swarmclaw.SwarmCoordinator.status(run_id) do
      {:ok, run} -> send_json(conn, 200, %{run: run})
      {:error, :not_found} -> send_json(conn, 404, %{error: "Run not found"})
    end
  end

  get "/swarm/runs/:run_id/events" do
    limit =
      conn.params
      |> Map.get("limit", "200")
      |> parse_limit()

    events =
      Swarmclaw.SwarmCoordinator.events_since(0, 500)
      |> Enum.filter(fn event ->
        payload = Map.get(event, :payload, %{})
        Map.get(payload, :run_id) == run_id || Map.get(payload, "run_id") == run_id
      end)
      |> Enum.take(limit)

    send_json(conn, 200, %{run_id: run_id, events: events})
  end

  get "/swarm/events" do
    last_sequence =
      conn.params
      |> Map.get("last_sequence", "0")
      |> parse_non_negative_int(0)

    duration_ms =
      conn.params
      |> Map.get("duration_ms", "20000")
      |> parse_non_negative_int(20_000)
      |> min(30_000)

    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_header("connection", "keep-alive")
      |> send_chunked(200)

    stream_events(conn, last_sequence, System.monotonic_time(:millisecond) + duration_ms)
  end

  post "/approval/session/reset" do
    :ok = Swarmclaw.Tools.Approval.reset_session()

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{status: "ok"}))
  end

  match _ do
    send_resp(conn, 404, "Not Found")
  end

  defp resolve_provider(name) do
    case String.downcase(to_string(name)) do
      "gemini" -> Swarmclaw.Provider.Gemini
      "openai" -> Swarmclaw.Provider.OpenAI
      "anthropic" -> Swarmclaw.Provider.Anthropic
      "openrouter" -> Swarmclaw.Provider.OpenRouter
      _ -> Swarmclaw.Provider.Gemini
    end
  end

  defp send_to_agent(agent_id, message, channel, correlation_id) do
    # Lookup Agent via Registry then message pass
    case Registry.lookup(Swarmclaw.Registry, {:agent, agent_id}) do
      [{_pid, _}] ->
        Swarmclaw.Agent.send_message(agent_id, message, channel, %{correlation_id: correlation_id})
        :ok
      [] ->
        Logger.error("Agent #{agent_id} not registered.")
        :error
    end
  end

  defp correlation_id(conn, payload) do
    header_id = List.first(get_req_header(conn, "x-correlation-id"))

    payload_id =
      case payload do
        map when is_map(map) ->
          to_string(
            map["correlation_id"] ||
              map["event_id"] ||
              map["id"] ||
              map["update_id"] ||
              ""
          )

        _ ->
          ""
      end

    cond do
      is_binary(header_id) and String.trim(header_id) != "" -> String.trim(header_id)
      is_binary(payload_id) and String.trim(payload_id) != "" -> "wh-" <> String.trim(payload_id)
      true -> "wh-" <> Integer.to_string(System.unique_integer([:positive]))
    end
  end

  defp parse_limit(raw) do
    case Integer.parse(to_string(raw)) do
      {value, _} when value > 0 and value <= 500 -> value
      _ -> 50
    end
  end

  defp parse_non_negative_int(raw, fallback) do
    case Integer.parse(to_string(raw)) do
      {value, _} when value >= 0 -> value
      _ -> fallback
    end
  end

  defp merge_contexts(payload) do
    files =
      payload
      |> Map.get("context_files", [])
      |> normalize_string_list()
      |> Enum.map(&%{"type" => "file", "path" => &1})

    inline_items =
      payload
      |> Map.get("contexts", [])
      |> normalize_context_items()

    inline_text =
      payload
      |> Map.get("inline_context", "")
      |> to_string()
      |> String.trim()

    inline_text_items =
      if inline_text == "" do
        []
      else
        [%{"type" => "text", "content" => inline_text}]
      end

    files ++ inline_items ++ inline_text_items
  end

  defp normalize_string_list(values) when is_list(values) do
    values
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_string_list(_), do: []

  defp normalize_context_items(values) when is_list(values) do
    Enum.filter(values, fn
      %{"type" => t} when is_binary(t) -> true
      _ -> false
    end)
  end

  defp normalize_context_items(_), do: []

  defp format_timestamp(%DateTime{} = ts), do: DateTime.to_iso8601(ts)
  defp format_timestamp(value), do: to_string(value)

  defp send_json(conn, status, payload) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(payload))
  end

  defp stream_events(conn, last_sequence, deadline_ms) do
    now_ms = System.monotonic_time(:millisecond)

    if now_ms >= deadline_ms do
      conn
    else
      events = Swarmclaw.SwarmCoordinator.events_since(last_sequence, 100)

      {conn, next_sequence} =
        Enum.reduce(events, {conn, last_sequence}, fn event, {chunk_conn, _seq} ->
          payload = Jason.encode!(event)

          case chunk(chunk_conn, "id: #{event.sequence}\nevent: swarm\ndata: #{payload}\n\n") do
            {:ok, updated_conn} -> {updated_conn, event.sequence}
            {:error, _} -> {chunk_conn, event.sequence}
          end
        end)

      Process.sleep(700)
      stream_events(conn, next_sequence, deadline_ms)
    end
  end

  defp swarm_html do
    """
    <!doctype html>
    <html lang="en">
    <head>
      <meta charset="utf-8"/>
      <meta name="viewport" content="width=device-width,initial-scale=1"/>
      <title>SWARMCLAW // Operations Console</title>
      <style>
        @import url('https://fonts.googleapis.com/css2?family=JetBrains+Mono:wght@400;500;600&family=Sora:wght@300;400;500;600;700&display=swap');
        :root{
          --bg:#0b0f16;--panel:#121827;--panel2:#161e31;--line:#273047;--line2:#3a4666;
          --txt:#e7ecf5;--muted:#9aa8c7;--glow:#8ab4ff;--glow2:#6ee7ff;--cyan:#9ad7ff;
          --danger:#ff7a90;--warn:#ffd27d;--blue:#8aa3ff;
          --scanline:rgba(138,180,255,.01);
        }
        *{box-sizing:border-box;margin:0;padding:0}
        html{height:100%}
        body{
          min-height:100vh;
          background:radial-gradient(circle at top left,#111a33 0%,var(--bg) 55%);
          color:var(--txt);
          font-family:'Sora','Segoe UI',sans-serif;
          font-size:13px;
          overflow-x:hidden;
        }
        body::before{
          content:'';position:fixed;inset:0;pointer-events:none;z-index:9999;
          background:none;opacity:0;
        }
        body::after{
          content:'';position:fixed;inset:0;pointer-events:none;z-index:9998;
          background:radial-gradient(ellipse at 50% 0%,rgba(122,162,255,.05) 0%,transparent 60%),
                     radial-gradient(ellipse at 80% 100%,rgba(102,217,232,.04) 0%,transparent 40%);
        }

        /* ====== TOP BAR ====== */
        .topbar{
          display:flex;align-items:center;justify-content:space-between;
          padding:12px 20px;border-bottom:1px solid var(--line);
          background:#0f1628;
        }
        .logo{display:flex;align-items:center;gap:12px}
        .logo-icon{
          width:36px;height:36px;border:1px solid var(--line2);border-radius:8px;
          display:flex;align-items:center;justify-content:center;
          background:#121a2b;
        }
        .logo-icon svg{width:20px;height:20px;fill:var(--glow)}
        .logo-text{font-size:16px;font-weight:700;letter-spacing:.6px;color:var(--txt)}
        .logo-sub{font-size:10px;color:var(--muted);letter-spacing:1px;text-transform:uppercase}
        .status-bar{display:flex;gap:16px;align-items:center}
        .status-pill{
          display:flex;align-items:center;gap:6px;padding:4px 10px;
          border:1px solid var(--line);border-radius:20px;font-size:11px;background:transparent;
        }
        .status-dot{width:8px;height:8px;border-radius:50%;background:var(--glow);animation:blink 2s infinite}
        @keyframes blink{0%,100%{opacity:1}50%{opacity:.4}}

        /* ====== APP SHELL ====== */
        .app{display:grid;grid-template-columns:68px 1fr 300px;min-height:calc(100vh - 56px)}
        .content{overflow:auto}
        .rail{background:#0f1628;border-right:1px solid var(--line);padding:10px 8px;display:flex;flex-direction:column;gap:10px}
        .rail-group{display:flex;flex-direction:column;gap:8px}
        .rail-item{
          width:100%;height:44px;border-radius:12px;border:1px solid transparent;
          background:#121a2b;color:var(--muted);display:flex;align-items:center;justify-content:center;
          cursor:pointer;transition:all .2s
        }
        .rail-item svg{width:18px;height:18px;fill:currentColor}
        .rail-item:hover{color:var(--txt);border-color:var(--line2)}
        .rail-item.active{color:var(--txt);border-color:var(--line2);background:#182239}
        .rail-label{font-size:9px;color:var(--muted);text-align:center;margin-top:4px}
        .rail-spacer{flex:1}
        .right-rail{background:#0f1628;border-left:1px solid var(--line);padding:16px;display:flex;flex-direction:column;gap:12px}
        .right-rail .card{padding:14px}
        .right-rail h4{font-size:11px;text-transform:uppercase;letter-spacing:1.2px;color:var(--muted);margin-bottom:10px}

        /* ====== NAV TABS ====== */
        .nav{display:none}

        /* ====== PANELS ====== */
        .panel{display:none;padding:20px 22px}
        .panel.active{display:block}
        .section-title{
          font-size:11px;color:var(--muted);letter-spacing:2px;text-transform:uppercase;
          margin-bottom:12px;padding-bottom:6px;border-bottom:1px solid var(--line);
        }
        .grid2{display:grid;grid-template-columns:1fr 1fr;gap:16px}
        .grid3{display:grid;grid-template-columns:1fr 1fr 1fr;gap:16px}
        .grid4{display:grid;grid-template-columns:repeat(4,1fr);gap:12px}

        /* ====== CARDS ====== */
        .card{
          background:var(--panel);
          border:1px solid var(--line);border-radius:12px;padding:16px;
          box-shadow:0 6px 24px rgba(0,0,0,.25);
          position:relative;overflow:hidden;
        }
        .card h3{font-size:13px;color:var(--txt);letter-spacing:.3px;margin-bottom:12px;text-transform:none}

        /* ====== STAT CARDS ====== */
        .stat-card{
          background:var(--panel2);
          border:1px solid var(--line);border-radius:12px;padding:14px;text-align:center;
        }
        .stat-value{font-size:26px;font-weight:700;color:var(--txt)}
        .stat-label{font-size:10px;color:var(--muted);letter-spacing:.8px;text-transform:uppercase;margin-top:4px}

        /* ====== FORMS ====== */
        label{display:block;color:var(--muted);font-size:11px;letter-spacing:.5px;margin:10px 0 4px;text-transform:uppercase}
        input,textarea,select{
          width:100%;background:#0f172a;color:var(--txt);
          border:1px solid var(--line);border-radius:8px;padding:10px 12px;
          font-family:inherit;font-size:12px;outline:none;transition:border-color .2s;
        }
        input:focus,textarea:focus,select:focus{border-color:var(--glow);box-shadow:0 0 0 2px rgba(122,162,255,.15)}
        textarea{min-height:80px;resize:vertical}
        select{cursor:pointer;appearance:none;background-image:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='10' height='6'%3E%3Cpath d='M0 0l5 6 5-6z' fill='%235a9a5e'/%3E%3C/svg%3E");background-repeat:no-repeat;background-position:right 12px center}

        /* ====== BUTTONS ====== */
        .btn{
          display:inline-flex;align-items:center;gap:6px;
          padding:8px 16px;border-radius:6px;cursor:pointer;
          font-family:'Sora','Segoe UI',sans-serif;font-size:12px;letter-spacing:.2px;
          text-transform:uppercase;transition:all .2s;border:1px solid;
        }
        .btn-primary{background:#1b2a4a;border-color:var(--line2);color:var(--txt)}
        .btn-primary:hover{background:#223257;box-shadow:none}
        .btn-danger{background:rgba(255,42,94,.08);border-color:var(--danger);color:var(--danger)}
        .btn-danger:hover{background:rgba(255,42,94,.15);box-shadow:0 0 16px rgba(255,42,94,.2)}
        .btn-ghost{background:transparent;border-color:var(--line);color:var(--muted)}
        .btn-ghost:hover{border-color:var(--muted);color:var(--txt)}
        .btn-sm{padding:5px 10px;font-size:11px}
        .row{display:flex;gap:10px;align-items:center;margin-top:10px}

        /* ====== CHAT ====== */
        .chat-container{display:grid;grid-template-columns:240px 1fr;gap:0;height:calc(100vh - 140px)}
        .chat-sidebar{
          border-right:1px solid var(--line);padding:16px;overflow-y:auto;
          background:rgba(0,0,0,.2);
        }
        .chat-main{display:flex;flex-direction:column;height:100%}
        .chat-header{
          padding:12px 16px;border-bottom:1px solid var(--line);
          display:flex;align-items:center;justify-content:space-between;
          background:#111a2f;
        }
        .chat-messages{flex:1;overflow-y:auto;padding:16px;display:flex;flex-direction:column;gap:10px}
        .chat-input-bar{
          padding:12px 16px;border-top:1px solid var(--line);
          display:flex;gap:10px;background:rgba(0,0,0,.2);
        }
        .chat-input-bar input{flex:1}
        .msg{
          max-width:75%;padding:10px 14px;border-radius:10px;font-size:12px;
          line-height:1.6;word-wrap:break-word;white-space:pre-wrap;
        }
        .msg.user{
          align-self:flex-end;background:rgba(0,255,65,.1);
          border:1px solid rgba(0,255,65,.2);border-bottom-right-radius:2px;
        }
        .msg.assistant{
          align-self:flex-start;background:var(--panel2);
          border:1px solid var(--line);border-bottom-left-radius:2px;
        }
        .msg.system{
          align-self:center;color:var(--muted);font-size:11px;
          font-style:italic;padding:4px;
        }
        .agent-item{
          padding:8px 10px;border-radius:6px;cursor:pointer;
          border:1px solid transparent;margin-bottom:4px;transition:all .2s;
          display:flex;align-items:center;gap:8px;
        }
        .agent-item:hover{background:rgba(0,255,65,.05);border-color:var(--line)}
        .agent-item.selected{background:rgba(0,255,65,.08);border-color:var(--glow)}
        .agent-dot{width:8px;height:8px;border-radius:50%;background:var(--glow);box-shadow:0 0 4px var(--glow);flex-shrink:0}
        .agent-name{font-size:12px;color:var(--txt)}
        .agent-meta{font-size:10px;color:var(--muted)}

        /* ====== LOG/CONSOLE ====== */
        .console{
          background:#0f172a;border:1px solid var(--line);border-radius:8px;
          padding:12px;font-size:11px;line-height:1.6;
          max-height:300px;overflow-y:auto;color:var(--txt);
          font-family:'JetBrains Mono',monospace;
        }

        /* ====== COMMAND BAR ====== */
        .command-bar{display:flex;align-items:center;gap:8px;flex:1;max-width:720px;margin:0 16px}
        .command-bar input{
          background:#0f172a;border:1px solid var(--line);color:var(--txt);
          border-radius:10px;padding:8px 12px;font-size:12px;width:100%;
        }
        .console .ts{color:var(--muted)}
        .console .evt{color:var(--cyan)}
        .console .err{color:var(--danger)}

        /* ====== TOOLS TABLE ====== */
        .tool-grid{display:grid;grid-template-columns:1fr 1fr;gap:10px}
        .tool-item{
          padding:10px;border:1px solid var(--line);border-radius:8px;
          background:rgba(0,0,0,.2);transition:border-color .2s;
        }
        .tool-item:hover{border-color:var(--glow)}
        .tool-name{color:var(--glow);font-size:12px;font-weight:600}
        .tool-desc{color:var(--muted);font-size:11px;margin-top:4px}

        /* ====== CHANNELS ====== */
        .channel-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:12px}
        .channel-item{
          padding:14px;border:1px solid var(--line);border-radius:10px;background:rgba(0,0,0,.16)
        }
        .channel-top{display:flex;justify-content:space-between;align-items:center;margin-bottom:8px}
        .channel-name{font-weight:700;color:var(--txt);font-size:13px;text-transform:capitalize}
        .badge{
          border:1px solid var(--line2);padding:2px 8px;border-radius:999px;font-size:10px;color:var(--muted)
        }
        .badge.ok{border-color:rgba(102,217,232,.5);color:var(--glow2)}
        .channel-meta{font-size:11px;color:var(--muted);line-height:1.5}
        .mono{font-family:Consolas,'Courier New',monospace;color:var(--cyan)}

        /* ====== RUNS ====== */
        .run-item{
          padding:10px;border:1px solid var(--line);border-radius:8px;
          margin-bottom:8px;cursor:pointer;background:rgba(0,0,0,.15);transition:all .2s;
        }
        .run-item:hover{border-color:var(--line2)}
        .run-item.selected{border-color:var(--glow);box-shadow:0 0 12px rgba(0,255,65,.15)}
        .run-id{color:var(--glow);font-size:12px;font-weight:600}
        .run-status{font-size:11px;margin-top:4px}
        .s-running{color:var(--warn)}
        .s-completed{color:var(--glow2)}
        .s-error,.s-failed{color:var(--danger)}

        /* ====== TIMELINE ====== */
        .timeline{
          max-height:500px;overflow-y:auto;border:1px solid var(--line);
          border-radius:8px;padding:12px;background:#040a06;
        }
        .tl-event{padding:8px 0;border-bottom:1px dashed rgba(26,58,31,.5);font-size:12px}
        .tl-event:last-child{border:none}
        .tl-type{color:var(--cyan);font-weight:500}
        .tl-ts{color:var(--muted);font-size:10px}

        /* ====== SCROLLBAR ====== */
        ::-webkit-scrollbar{width:6px}
        ::-webkit-scrollbar-track{background:var(--bg)}
        ::-webkit-scrollbar-thumb{background:var(--line);border-radius:3px}
        ::-webkit-scrollbar-thumb:hover{background:var(--line2)}

        /* ====== RESPONSIVE ====== */
        @media(max-width:1100px){.app{grid-template-columns:68px 1fr}.right-rail{display:none}}
        @media(max-width:900px){.app{grid-template-columns:1fr}.rail{flex-direction:row;justify-content:space-around;border-right:none;border-bottom:1px solid var(--line)}.grid2,.grid3,.grid4{grid-template-columns:1fr}.chat-container{grid-template-columns:1fr}}
      </style>
    </head>
    <body>
      <!-- ===== TOP BAR ===== -->
      <div class="topbar">
        <div class="logo">
          <div class="logo-icon">
            <svg viewBox="0 0 24 24"><path d="M12 2C6.48 2 2 6.48 2 12s4.48 10 10 10 10-4.48 10-10S17.52 2 12 2zm-1 17.93c-3.95-.49-7-3.85-7-7.93 0-.62.08-1.21.21-1.79L9 15v1c0 1.1.9 2 2 2v1.93zm6.9-2.54c-.26-.81-1-1.39-1.9-1.39h-1v-3c0-.55-.45-1-1-1H8v-2h2c.55 0 1-.45 1-1V7h2c1.1 0 2-.9 2-2v-.41c2.93 1.19 5 4.06 5 7.41 0 2.08-.8 3.97-2.1 5.39z"/></svg>
          </div>
          <div>
            <div class="logo-text">SWARMCLAW</div>
            <div class="logo-sub">Operations Console v0.1</div>
          </div>
        </div>
        <div class="command-bar">
          <input id="cmd-input" placeholder="Command palette: launch agent, run swarm, open channels..."/>
          <button class="btn btn-ghost btn-sm" onclick="showQuickLaunchModal()">New Agent</button>
          <button class="btn btn-ghost btn-sm" onclick="document.querySelector('[data-panel=&quot;swarm&quot;]').click()">Swarm Run</button>
        </div>
        <div class="status-bar">
          <div class="status-pill"><div class="status-dot"></div><span id="sys-status">ONLINE</span></div>
          <div class="status-pill"><span id="sys-agents">0</span>&nbsp;agents</div>
          <div class="status-pill"><span id="sys-tools">0</span>&nbsp;tools</div>
          <div class="status-pill"><span id="sys-mem">0</span>&nbsp;MB</div>
          <div class="status-pill">OTP <span id="sys-otp">?</span></div>
        </div>
      </div>

      <div class="app">
      <!-- ===== RAIL ===== -->
      <div class="rail">
        <div class="rail-group">
          <button class="rail-item active" data-panel="dashboard" title="Dashboard">
            <svg viewBox="0 0 24 24"><path d="M3 13h8V3H3v10zm0 8h8v-6H3v6zm10 0h8V11h-8v10zm0-18v6h8V3h-8z"/></svg>
          </button>
          <button class="rail-item" data-panel="agents" title="Agents">
            <svg viewBox="0 0 24 24"><path d="M12 12c2.21 0 4-1.79 4-4s-1.79-4-4-4-4 1.79-4 4 1.79 4 4 4zm-6 8c0-2.67 5.33-4 6-4s6 1.33 6 4v2H6v-2z"/></svg>
          </button>
          <button class="rail-item" data-panel="channels" title="Channels">
            <svg viewBox="0 0 24 24"><path d="M4 6h16v2H4V6zm0 5h16v2H4v-2zm0 5h10v2H4v-2z"/></svg>
          </button>
          <button class="rail-item" data-panel="swarm" title="Swarm Ops">
            <svg viewBox="0 0 24 24"><path d="M12 2l4 8h-8l4-8zm-6 9h12v11H6V11z"/></svg>
          </button>
          <button class="rail-item" data-panel="tools" title="Tools">
            <svg viewBox="0 0 24 24"><path d="M14.7 6.3l3 3-8.4 8.4H6.3v-3l8.4-8.4zM17.3 3l3.7 3.7-1.6 1.6-3-3L17.3 3z"/></svg>
          </button>
          <button class="rail-item" data-panel="logs" title="Event Log">
            <svg viewBox="0 0 24 24"><path d="M4 4h16v2H4V4zm0 5h16v2H4V9zm0 5h10v2H4v-2z"/></svg>
          </button>
        </div>
        <div class="rail-spacer"></div>
        <div class="rail-group">
          <button class="rail-item" title="Settings" onclick="document.querySelector('[data-panel=\"channels\"]').click()">
            <svg viewBox="0 0 24 24"><path d="M19.14 12.94c.04-.31.06-.63.06-.94s-.02-.63-.06-.94l2.03-1.58-1.92-3.32-2.39.96a7.028 7.028 0 0 0-1.63-.94L14.5 2h-5l-.73 2.18c-.58.23-1.12.53-1.63.94l-2.39-.96L2.83 7.48l2.03 1.58c-.04.31-.06.63-.06.94s.02.63.06.94L2.83 13.52l1.92 3.32 2.39-.96c.51.41 1.05.71 1.63.94L9.5 22h5l.73-2.18c.58-.23 1.12-.53 1.63-.94l2.39.96 1.92-3.32-2.03-1.58zM12 15.5A3.5 3.5 0 1 1 12 8a3.5 3.5 0 0 1 0 7.5z"/></svg>
          </button>
        </div>
      </div>

      <div class="content">

      <!-- ===== DASHBOARD ===== -->
      <div class="panel active" id="panel-dashboard">
        <div class="grid4" id="stat-cards" style="margin-bottom:20px">
          <div class="stat-card"><div class="stat-value" id="d-agents">0</div><div class="stat-label">Active Agents</div></div>
          <div class="stat-card"><div class="stat-value" id="d-tools">0</div><div class="stat-label">Tools Available</div></div>
          <div class="stat-card"><div class="stat-value" id="d-channels">0</div><div class="stat-label">Channels</div></div>
          <div class="stat-card"><div class="stat-value" id="d-mem">0</div><div class="stat-label">Memory (MB)</div></div>
        </div>
        <div class="grid2">
          <div class="card">
            <h3>Quick Launch Agent</h3>
            <label>Agent ID</label>
            <input id="ql-id" placeholder="e.g. alpha"/>
            <label>Provider</label>
            <select id="ql-provider">
              <option value="openrouter" selected>OpenRouter</option>
              <option value="gemini">Gemini</option>
              <option value="openai">OpenAI</option>
              <option value="anthropic">Anthropic</option>
            </select>
            <label>System Prompt</label>
            <textarea id="ql-prompt">You are a helpful autonomous agent.</textarea>
            <div class="row">
              <button class="btn btn-primary" onclick="quickLaunch()">Deploy Agent</button>
            </div>
            <div id="ql-result" style="margin-top:10px;font-size:11px;color:var(--muted)"></div>
          </div>
          <div class="card">
            <h3>System Console</h3>
            <div id="dash-console" class="console">Swarmclaw Operations Console initialized.<br/>Awaiting commands...</div>
          </div>
        </div>
      </div>

      <!-- ===== CHANNELS ===== -->
      <div class="panel" id="panel-channels">
        <div class="grid2" style="margin-bottom:14px">
          <div class="card">
            <h3>Channel Integrations</h3>
            <div style="color:var(--muted);font-size:12px;margin-top:8px;line-height:1.6">
              Telegram, WhatsApp, and Discord are configured in server config and exposed via webhook routes.
              Enable them in environment/config, then point each platform webhook to <span class="mono">/channels/&lt;name&gt;/webhook</span>.
            </div>
          </div>
          <div class="card">
            <h3>External Webhooks</h3>
            <div class="channel-meta">Status: <span id="tunnel-status" class="mono">checking...</span></div>
            <div class="channel-meta" style="margin-top:8px">Public URL: <span id="tunnel-url" class="mono">n/a</span></div>
            <div class="row" style="margin-top:12px">
              <button class="btn btn-primary btn-sm" onclick="copyTunnelUrl()">Copy URL</button>
            </div>
          </div>
        </div>
        <div id="channels-grid" class="channel-grid">Loading channel configuration...</div>
      </div>

      <!-- ===== AGENTS CHAT ===== -->
      <div class="panel" id="panel-agents">
        <div class="chat-container">
          <div class="chat-sidebar">
            <div class="section-title">Active Agents</div>
            <div id="agent-list"></div>
            <div style="margin-top:16px">
              <button class="btn btn-primary btn-sm" style="width:100%" onclick="showQuickLaunchModal()">+ New Agent</button>
            </div>
          </div>
          <div class="chat-main">
            <div class="chat-header">
              <div>
                <span style="color:var(--glow);font-weight:600" id="chat-agent-name">Select an agent</span>
                <span style="color:var(--muted);font-size:11px;margin-left:8px" id="chat-agent-meta"></span>
              </div>
              <div>
                <button class="btn btn-ghost btn-sm" onclick="refreshChat()">Refresh</button>
                <button class="btn btn-danger btn-sm" onclick="terminateAgent()">Terminate</button>
              </div>
            </div>
            <div class="chat-messages" id="chat-messages">
              <div class="msg system">Select or create an agent to begin chatting.</div>
            </div>
            <div class="chat-input-bar">
              <input id="chat-input" placeholder="Type a message..." onkeydown="if(event.key==='Enter')sendChat()"/>
              <button class="btn btn-primary" onclick="sendChat()">Send</button>
            </div>
          </div>
        </div>
      </div>

      <!-- ===== SWARM OPS ===== -->
      <div class="panel" id="panel-swarm">
        <div class="grid3">
          <div class="card">
            <h3>Launch Swarm Run</h3>
            <label>Agent IDs (comma-separated)</label>
            <input id="sw-agents" placeholder="alpha,beta,gamma"/>
            <label>Task Prompt</label>
            <textarea id="sw-prompt">Investigate the topic and return concise findings.</textarea>
            <label>Context (optional)</label>
            <textarea id="sw-context" placeholder="Additional context..." style="min-height:60px"></textarea>
            <div class="row">
              <input id="sw-share" type="checkbox" checked style="width:auto"/>
              <label for="sw-share" style="margin:0">Share results across agents</label>
            </div>
            <div class="row">
              <button class="btn btn-primary" onclick="launchSwarm()">Launch Swarm</button>
              <button class="btn btn-ghost" onclick="refreshRuns()">Refresh</button>
            </div>
          </div>
          <div class="card">
            <h3>Recent Runs</h3>
            <div id="sw-runs" style="max-height:500px;overflow-y:auto">No runs yet.</div>
          </div>
          <div class="card">
            <h3 id="sw-tl-title">Run Timeline</h3>
            <div id="sw-timeline" class="timeline">Select a run to view events.</div>
          </div>
        </div>
      </div>

      <!-- ===== TOOLS ===== -->
      <div class="panel" id="panel-tools">
        <div class="section-title">Registered Tools</div>
        <div id="tools-grid" class="tool-grid">Loading tools...</div>
      </div>

      <!-- ===== EVENT LOG ===== -->
      <div class="panel" id="panel-logs">
        <div class="section-title">Real-time Event Stream</div>
        <div id="event-log" class="console" style="max-height:calc(100vh - 200px)">Connecting to event stream...</div>
      </div>

      </div>

      <div class="right-rail">
        <div class="card">
          <h4>System</h4>
          <div class="channel-meta">Agents: <span class="mono" id="rr-agents">0</span></div>
          <div class="channel-meta">Tools: <span class="mono" id="rr-tools">0</span></div>
          <div class="channel-meta">Memory: <span class="mono" id="rr-mem">0</span> MB</div>
          <div class="channel-meta">OTP: <span class="mono" id="rr-otp">?</span></div>
        </div>
        <div class="card">
          <h4>External Webhooks</h4>
          <div class="channel-meta">Status: <span id="rr-tunnel-status" class="mono">checking...</span></div>
          <div class="channel-meta" style="margin-top:6px">URL: <span id="rr-tunnel-url" class="mono">n/a</span></div>
          <div class="row" style="margin-top:10px">
            <button class="btn btn-primary btn-sm" onclick="copyTunnelUrl()">Copy URL</button>
          </div>
        </div>
        <div class="card">
          <h4>Quick Actions</h4>
          <div class="row" style="margin-top:6px">
            <button class="btn btn-ghost btn-sm" onclick="showQuickLaunchModal()">New Agent</button>
            <button class="btn btn-ghost btn-sm" onclick="document.querySelector('[data-panel=\"swarm\"]').click()">Swarm Run</button>
          </div>
        </div>
      </div>
      </div>

      <script>
        // ===== STATE =====
        let selectedAgentId = null;
        let selectedRunId = null;
        let lastSequence = 0;
        let chatPollTimer = null;

        // ===== NAV =====
        document.querySelectorAll('.rail-item').forEach(tab => {
          tab.addEventListener('click', () => {
            document.querySelectorAll('.rail-item').forEach(t => t.classList.remove('active'));
            document.querySelectorAll('.panel').forEach(p => p.classList.remove('active'));
            tab.classList.add('active');
            document.getElementById('panel-' + tab.dataset.panel).classList.add('active');
            if (tab.dataset.panel === 'tools') loadTools();
            if (tab.dataset.panel === 'agents') refreshAgentList();
            if (tab.dataset.panel === 'channels') loadChannels();
          });
        });

        // ===== CONSOLE LOG =====
        function clog(msg, type) {
          const el = document.getElementById('dash-console');
          const ts = new Date().toLocaleTimeString('en-US', {hour12:false});
          const cls = type === 'err' ? 'err' : type === 'evt' ? 'evt' : '';
          el.innerHTML = `<span class="ts">[${ts}]</span> <span class="${cls}">${escHtml(msg)}</span><br>` + el.innerHTML;
        }

        function elog(msg, type) {
          const el = document.getElementById('event-log');
          const ts = new Date().toLocaleTimeString('en-US', {hour12:false});
          const cls = type === 'err' ? 'err' : type === 'evt' ? 'evt' : '';
          el.innerHTML = `<span class="ts">[${ts}]</span> <span class="${cls}">${escHtml(msg)}</span><br>` + el.innerHTML;
        }

        function escHtml(s){return String(s).replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;')}

        // ===== STATUS POLLING =====
        async function pollStatus() {
          try {
            const r = await fetch('/api/status');
            const d = await r.json();
            document.getElementById('sys-agents').textContent = d.agents_active;
            document.getElementById('sys-tools').textContent = d.tools_available;
            document.getElementById('sys-mem').textContent = d.memory_mb;
            document.getElementById('sys-otp').textContent = d.otp_release;
            document.getElementById('d-agents').textContent = d.agents_active;
            document.getElementById('d-tools').textContent = d.tools_available;
            document.getElementById('d-channels').textContent = d.channels_active;
            document.getElementById('d-mem').textContent = d.memory_mb;
            document.getElementById('rr-agents').textContent = d.agents_active;
            document.getElementById('rr-tools').textContent = d.tools_available;
            document.getElementById('rr-mem').textContent = d.memory_mb;
            document.getElementById('rr-otp').textContent = d.otp_release;
          } catch(e) {
            document.getElementById('sys-status').textContent = 'OFFLINE';
          }
        }

        // ===== QUICK LAUNCH =====
        async function quickLaunch() {
          const id = document.getElementById('ql-id').value.trim();
          const provider = document.getElementById('ql-provider').value;
          const prompt = document.getElementById('ql-prompt').value;
          const result = document.getElementById('ql-result');
          if (!id) { result.textContent = 'ERROR: Agent ID required'; return; }

          try {
            const r = await fetch('/api/agents', {
              method: 'POST',
              headers: {'content-type':'application/json'},
              body: JSON.stringify({id, provider, system_prompt: prompt})
            });
            const d = await r.json();
            if (r.ok) {
              result.innerHTML = '<span style="color:var(--glow)">Agent ' + escHtml(id) + ' deployed successfully.</span>';
              clog('AGENT DEPLOYED: ' + id + ' [' + provider + ']', 'evt');
              pollStatus();
              refreshAgentList();
            } else {
              result.innerHTML = '<span style="color:var(--danger)">' + escHtml(d.error) + '</span>';
              clog('DEPLOY FAILED: ' + (d.error || 'unknown'), 'err');
            }
          } catch(e) {
            result.textContent = 'Network error';
          }
        }

        function showQuickLaunchModal() {
          document.querySelectorAll('.nav-tab').forEach(t => t.classList.remove('active'));
          document.querySelectorAll('.panel').forEach(p => p.classList.remove('active'));
          document.querySelector('[data-panel="dashboard"]').classList.add('active');
          document.getElementById('panel-dashboard').classList.add('active');
          document.getElementById('ql-id').focus();
        }

        // ===== AGENT LIST =====
        async function refreshAgentList() {
          try {
            const r = await fetch('/api/agents');
            const d = await r.json();
            const list = document.getElementById('agent-list');
            if (!d.agents.length) {
              list.innerHTML = '<div style="color:var(--muted);font-size:11px;padding:10px">No active agents. Deploy one from Dashboard.</div>';
              return;
            }
            list.innerHTML = d.agents.map(a => `
              <div class="agent-item ${selectedAgentId===a.id?'selected':''}" onclick="selectAgent('${escHtml(a.id)}')">
                <div class="agent-dot"></div>
                <div>
                  <div class="agent-name">${escHtml(a.id)}</div>
                  <div class="agent-meta">${escHtml(a.provider.split('.').pop())} &middot; ${a.history_length} msgs</div>
                </div>
              </div>
            `).join('');
          } catch(e) {}
        }

        async function selectAgent(id) {
          selectedAgentId = id;
          document.getElementById('chat-agent-name').textContent = id;
          refreshAgentList();
          await refreshChat();
          if (chatPollTimer) clearInterval(chatPollTimer);
          chatPollTimer = setInterval(refreshChat, 2000);
        }

        async function refreshChat() {
          if (!selectedAgentId) return;
          try {
            const r = await fetch('/api/agents/' + encodeURIComponent(selectedAgentId));
            const d = await r.json();
            if (!r.ok) return;
            document.getElementById('chat-agent-meta').textContent = d.provider.split('.').pop() + ' | ' + d.active_tasks + ' active tasks';
            const el = document.getElementById('chat-messages');
            if (!d.history.length) {
              el.innerHTML = '<div class="msg system">Agent is ready. Send a message to begin.</div>';
              return;
            }
            const wasAtBottom = el.scrollHeight - el.scrollTop - el.clientHeight < 40;
            el.innerHTML = d.history.map(m => `<div class="msg ${m.role}">${escHtml(m.content)}</div>`).join('');
            if (wasAtBottom) el.scrollTop = el.scrollHeight;
          } catch(e) {}
        }

        async function sendChat() {
          if (!selectedAgentId) return;
          const input = document.getElementById('chat-input');
          const msg = input.value.trim();
          if (!msg) return;
          input.value = '';

          // Optimistic render
          const el = document.getElementById('chat-messages');
          el.innerHTML += `<div class="msg user">${escHtml(msg)}</div>`;
          el.scrollTop = el.scrollHeight;

          try {
            await fetch('/api/agents/' + encodeURIComponent(selectedAgentId) + '/chat', {
              method: 'POST',
              headers: {'content-type':'application/json'},
              body: JSON.stringify({message: msg})
            });
            clog('MSG -> ' + selectedAgentId + ': ' + msg.slice(0, 80), 'evt');
            setTimeout(refreshChat, 1500);
          } catch(e) {
            clog('Failed to send message', 'err');
          }
        }

        async function terminateAgent() {
          if (!selectedAgentId) return;
          if (!confirm('Terminate agent ' + selectedAgentId + '?')) return;
          try {
            await fetch('/api/agents/' + encodeURIComponent(selectedAgentId), {method:'DELETE'});
            clog('AGENT TERMINATED: ' + selectedAgentId, 'err');
            selectedAgentId = null;
            document.getElementById('chat-agent-name').textContent = 'Select an agent';
            document.getElementById('chat-agent-meta').textContent = '';
            document.getElementById('chat-messages').innerHTML = '<div class="msg system">Agent terminated.</div>';
            refreshAgentList();
            pollStatus();
          } catch(e) {}
        }

        // ===== TOOLS =====
        async function loadTools() {
          try {
            const r = await fetch('/tools');
            const d = await r.json();
            const grid = document.getElementById('tools-grid');
            if (!d.tools.length) { grid.textContent = 'No tools registered.'; return; }
            grid.innerHTML = d.tools.map(t => `
              <div class="tool-item">
                <div class="tool-name">${escHtml(t.name || t.function?.name || 'unknown')}</div>
                <div class="tool-desc">${escHtml(t.description || t.function?.description || '')}</div>
              </div>
            `).join('');
          } catch(e) { document.getElementById('tools-grid').textContent = 'Failed to load tools.'; }
        }

        // ===== CHANNELS =====
        async function loadChannels() {
          try {
            const r = await fetch('/api/channels');
            const d = await r.json();
            const grid = document.getElementById('channels-grid');
            if (!(d.channels || []).length) {
              grid.innerHTML = '<div class="channel-item">No channels available.</div>';
              return;
            }

            grid.innerHTML = d.channels.map(c => {
              const activeBadge = c.active ? '<span class="badge ok">active</span>' : '<span class="badge">inactive</span>';
              const enabledBadge = c.enabled ? '<span class="badge ok">enabled</span>' : '<span class="badge">disabled</span>';
              const credsBadge = c.credentials_present ? '<span class="badge ok">credentials set</span>' : '<span class="badge">credentials missing</span>';
              const requiredEnv = (c.required_env || []).map(e => `<span class="mono">${escHtml(e)}</span>`).join(', ');

              return `
                <div class="channel-item">
                  <div class="channel-top">
                    <div class="channel-name">${escHtml(c.name)}</div>
                    ${activeBadge}
                  </div>
                  <div class="channel-meta">${enabledBadge} &nbsp; ${credsBadge}</div>
                  <div class="channel-meta" style="margin-top:8px">Default Agent: <span class="mono">${escHtml(c.default_agent || 'default')}</span></div>
                  <div class="channel-meta">Webhook: <span class="mono">${escHtml(c.webhook_path)}</span></div>
                  <div class="channel-meta">Required ENV: ${requiredEnv || '<span class="mono">n/a</span>'}</div>
                </div>
              `;
            }).join('');
          } catch(e) {
            document.getElementById('channels-grid').innerHTML = '<div class="channel-item">Failed to load channels.</div>';
          }
        }

        async function loadTunnelStatus() {
          try {
            const r = await fetch('/api/tunnel');
            const d = await r.json();
            const statusEl = document.getElementById('tunnel-status');
            const urlEl = document.getElementById('tunnel-url');
            const rrStatus = document.getElementById('rr-tunnel-status');
            const rrUrl = document.getElementById('rr-tunnel-url');
            if (d.status === 'connected' && d.url) {
              statusEl.textContent = 'connected';
              urlEl.textContent = d.url;
              rrStatus.textContent = 'connected';
              rrUrl.textContent = d.url;
            } else {
              statusEl.textContent = 'disconnected';
              urlEl.textContent = 'n/a';
              rrStatus.textContent = 'disconnected';
              rrUrl.textContent = 'n/a';
            }
          } catch(e) {
            document.getElementById('tunnel-status').textContent = 'unavailable';
            document.getElementById('tunnel-url').textContent = 'n/a';
            document.getElementById('rr-tunnel-status').textContent = 'unavailable';
            document.getElementById('rr-tunnel-url').textContent = 'n/a';
          }
        }

        function copyTunnelUrl() {
          const url = document.getElementById('tunnel-url').textContent;
          if (!url || url === 'n/a') return;
          navigator.clipboard.writeText(url).then(() => {
            clog('Copied webhook URL', 'evt');
          });
        }

        // ===== SWARM OPS =====
        async function launchSwarm() {
          const agentIds = document.getElementById('sw-agents').value.split(',').map(s=>s.trim()).filter(Boolean);
          const prompt = document.getElementById('sw-prompt').value;
          const context = document.getElementById('sw-context').value.trim();
          const share = document.getElementById('sw-share').checked;
          if (!agentIds.length) { clog('No agent IDs specified','err'); return; }

          try {
            const r = await fetch('/swarm/run', {
              method:'POST',
              headers:{'content-type':'application/json'},
              body: JSON.stringify({
                agent_ids: agentIds, prompt, share_results: share,
                inline_context: context
              })
            });
            const d = await r.json();
            if (r.ok) {
              clog('SWARM RUN: ' + d.run_id, 'evt');
              refreshRuns();
            } else {
              clog('SWARM ERROR: ' + (d.error||'unknown'), 'err');
            }
          } catch(e) { clog('Network error','err'); }
        }

        async function refreshRuns() {
          try {
            const r = await fetch('/swarm/runs?limit=30');
            const d = await r.json();
            const el = document.getElementById('sw-runs');
            if (!(d.runs||[]).length) { el.textContent = 'No runs yet.'; return; }
            el.innerHTML = d.runs.map(run => `
              <div class="run-item ${selectedRunId===run.id?'selected':''}" onclick="selectRun('${run.id}')">
                <div class="run-id">${escHtml(run.id)}</div>
                <div class="run-status s-${run.status}">${run.status}</div>
                <div style="color:var(--muted);font-size:11px">${(run.agent_ids||[]).join(', ')}</div>
              </div>
            `).join('');
          } catch(e) {}
        }

        async function selectRun(id) {
          selectedRunId = id;
          document.getElementById('sw-tl-title').textContent = 'Timeline: ' + id.slice(0,12) + '...';
          refreshRuns();
          try {
            const r = await fetch('/swarm/runs/' + encodeURIComponent(id) + '/events?limit=200');
            const d = await r.json();
            const el = document.getElementById('sw-timeline');
            if (!(d.events||[]).length) { el.textContent = 'No events yet.'; return; }
            el.innerHTML = d.events.map(ev => `
              <div class="tl-event">
                <span class="tl-type">${escHtml(ev.type||'event')}</span>
                <span class="tl-ts">${ev.timestamp||''}</span>
                <div style="color:var(--txt);margin-top:4px">${escHtml(JSON.stringify(ev.payload||{}))}</div>
              </div>
            `).join('');
          } catch(e) {}
        }

        // ===== SSE EVENT STREAM =====
        function startEventStream() {
          const src = new EventSource('/swarm/events?last_sequence=' + lastSequence + '&duration_ms=25000');
          src.addEventListener('swarm', ev => {
            try {
              const d = JSON.parse(ev.data);
              lastSequence = Math.max(lastSequence, d.sequence || 0);
              elog('SWARM ' + (d.type||'event') + ': ' + JSON.stringify(d.payload||{}), 'evt');
              clog('EVENT ' + (d.type||'') + ': ' + JSON.stringify(d.payload||{}).slice(0,100), 'evt');
              refreshRuns();
              if (selectedRunId && d.payload && d.payload.run_id === selectedRunId) selectRun(selectedRunId);
            } catch(e){}
          });
          src.onerror = () => { src.close(); setTimeout(startEventStream, 2000); };
        }

        // ===== INIT =====
        pollStatus();
        setInterval(pollStatus, 3000);
        setInterval(loadTunnelStatus, 5000);
        refreshAgentList();
        setInterval(refreshAgentList, 5000);
        refreshRuns();
        loadTools();
        loadChannels();
        loadTunnelStatus();
        startEventStream();
        elog('Swarmclaw event stream connected.', 'evt');
      </script>
    </body>
    </html>
    """
  end

  # Returns configured verify_token for a channel (used for Meta/WhatsApp hub verification).
  defp channel_verify_token(channel_name) do
    Application.get_env(:swarmclaw, :channels, [])
    |> Keyword.get(String.to_atom(channel_name), [])
    |> Keyword.get(:verify_token)
  end

  defp tunnel_url_file do
    System.get_env("SWARMCLAW_TUNNEL_URL_FILE") ||
      Path.expand("tunnel_url.txt", File.cwd!())
  end

  defp read_tunnel_url do
    case File.read(tunnel_url_file()) do
      {:ok, content} ->
        url = String.trim(content)
        if url == "" do
          {:error, :empty}
        else
          {:ok, url}
        end

      {:error, _} = err ->
        err
    end
  end

  defp channel_required_env("telegram"), do: ["TELEGRAM_BOT_TOKEN"]
  defp channel_required_env("whatsapp"), do: ["WHATSAPP_PHONE_NUMBER_ID", "WHATSAPP_ACCESS_TOKEN", "WHATSAPP_VERIFY_TOKEN"]
  defp channel_required_env("discord"), do: ["DISCORD_BOT_TOKEN"]
  defp channel_required_env(_), do: []

  defp channel_credentials_present?("telegram", opts) do
    present?(Keyword.get(opts, :bot_token))
  end

  defp channel_credentials_present?("whatsapp", opts) do
    present?(Keyword.get(opts, :phone_number_id)) and
      present?(Keyword.get(opts, :access_token)) and
      present?(Keyword.get(opts, :verify_token))
  end

  defp channel_credentials_present?("discord", opts) do
    present?(Keyword.get(opts, :bot_token))
  end

  defp channel_credentials_present?(_, _), do: false

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(value), do: not is_nil(value)
end
