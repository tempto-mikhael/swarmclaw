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
      <meta charset="utf-8" />
      <meta name="viewport" content="width=device-width, initial-scale=1" />
      <title>ZeroClaw Swarm Ops</title>
      <style>
        :root {
          --bg: #060b06;
          --panel: #0c160c;
          --line: #1f3a1f;
          --txt: #b9ffbf;
          --muted: #79c27e;
          --glow: #35ff5f;
          --danger: #ff4b6a;
        }
        * { box-sizing: border-box; }
        body {
          margin: 0;
          background: radial-gradient(circle at top right, #113311 0%, var(--bg) 45%);
          color: var(--txt);
          font-family: Consolas, "Courier New", monospace;
        }
        .wrap { max-width: 1200px; margin: 0 auto; padding: 20px; }
        .title {
          font-size: 24px;
          letter-spacing: 2px;
          text-transform: uppercase;
          color: var(--glow);
          text-shadow: 0 0 10px rgba(53,255,95,.45);
          margin-bottom: 6px;
        }
        .subtitle { color: var(--muted); margin-bottom: 18px; }
        .grid { display: grid; grid-template-columns: 1fr 1fr 1fr; gap: 16px; }
        .card {
          background: linear-gradient(180deg, rgba(12,22,12,.96), rgba(8,15,8,.96));
          border: 1px solid var(--line);
          border-radius: 10px;
          padding: 14px;
          box-shadow: inset 0 0 18px rgba(53,255,95,.08), 0 0 16px rgba(0,0,0,.45);
        }
        .card h3 { margin: 0 0 10px 0; color: var(--glow); font-size: 14px; letter-spacing: 1px; }
        label { display: block; color: var(--muted); font-size: 12px; margin: 8px 0 4px; }
        input, textarea {
          width: 100%;
          background: #081008;
          color: var(--txt);
          border: 1px solid var(--line);
          border-radius: 6px;
          padding: 9px;
          outline: none;
          font-family: inherit;
        }
        textarea { min-height: 120px; resize: vertical; }
        .row { display: flex; gap: 10px; align-items: center; margin-top: 10px; }
        .btn {
          background: #0e260f;
          border: 1px solid #2d6d2f;
          color: var(--glow);
          padding: 8px 12px;
          border-radius: 6px;
          cursor: pointer;
          font-family: inherit;
          text-transform: uppercase;
          letter-spacing: .5px;
        }
        .btn:hover { box-shadow: 0 0 12px rgba(53,255,95,.25); }
        .log {
          background: #071007;
          border: 1px solid var(--line);
          border-radius: 6px;
          padding: 10px;
          min-height: 120px;
          white-space: pre-wrap;
          color: #a9f6ad;
        }
        .runs { max-height: 420px; overflow: auto; }
        .chips { display: flex; flex-wrap: wrap; gap: 6px; margin-bottom: 10px; }
        .chip {
          border: 1px solid #1d3f1e;
          border-radius: 999px;
          padding: 3px 8px;
          font-size: 11px;
          background: #0a150a;
          color: var(--txt);
        }
        .run {
          border: 1px solid #1d3f1e;
          border-radius: 6px;
          padding: 8px;
          margin-bottom: 8px;
          background: rgba(8,18,8,.85);
          cursor: pointer;
        }
        .run.selected {
          border-color: #35ff5f;
          box-shadow: 0 0 8px rgba(53,255,95,.3);
        }
        .run .id { color: var(--glow); font-size: 12px; }
        .status-running { color: #ffd866; }
        .status-completed { color: #79ff8f; }
        .status-error { color: var(--danger); }
        .status-failed { color: var(--danger); }
        .timeline {
          max-height: 420px;
          overflow: auto;
          border: 1px solid var(--line);
          border-radius: 6px;
          background: #071007;
          padding: 10px;
        }
        .event {
          border-bottom: 1px dashed #1d3f1e;
          padding: 8px 0;
          font-size: 12px;
        }
        .event:last-child { border-bottom: none; }
        .event .etype { color: var(--glow); }
        .event .ets { color: var(--muted); }
        .dropzone {
          border: 1px dashed #2d6d2f;
          border-radius: 8px;
          padding: 12px;
          text-align: center;
          color: var(--muted);
          background: rgba(6, 18, 7, .65);
        }
        .dropzone.dragover {
          border-color: var(--glow);
          box-shadow: 0 0 12px rgba(53,255,95,.25);
          color: var(--glow);
        }
        .upload-list {
          margin-top: 8px;
          max-height: 100px;
          overflow: auto;
          border: 1px solid var(--line);
          border-radius: 6px;
          padding: 6px;
          font-size: 11px;
          background: #071007;
        }
      </style>
    </head>
    <body>
      <div class="wrap">
        <div class="title">ZeroClaw // Swarm Operations Console</div>
        <div class="subtitle">Multi-agent fanout, cross-context relay, and run telemetry</div>
        <div class="grid">
          <div class="card">
            <h3>Launch Swarm Run</h3>
            <label>Agent IDs (comma-separated)</label>
            <input id="agent_ids" value="alpha,beta,gamma" />
            <label>Task Prompt</label>
            <textarea id="prompt">Investigate issue and return concise findings.</textarea>
            <label>Context File Paths (one per line; supports csv, image, text)</label>
            <textarea id="context_files" placeholder="F:/data/report.csv&#10;F:/images/screenshot.png"></textarea>
            <label>Context Uploads (drag/drop files)</label>
            <div id="dropzone" class="dropzone">Drop files here or <input id="file_picker" type="file" multiple style="width:auto" /></div>
            <div id="upload_list" class="upload-list">No uploaded files.</div>
            <label>Inline Context</label>
            <textarea id="inline_context" placeholder="Optional direct context notes"></textarea>
            <div class="row">
              <input id="share_results" type="checkbox" checked style="width:auto" />
              <label for="share_results" style="margin:0">Cross-share peer results</label>
            </div>
            <div class="row">
              <button class="btn" id="launch">Launch</button>
              <button class="btn" id="refresh">Refresh Runs</button>
            </div>
            <label>Console Output</label>
            <div id="console" class="log"></div>
          </div>
          <div class="card">
            <h3>Recent Runs</h3>
            <div id="chips" class="chips"></div>
            <div id="runs" class="runs"></div>
          </div>
          <div class="card">
            <h3 id="timeline_title">Run Timeline</h3>
            <div id="timeline" class="timeline">Select a run to inspect event timeline.</div>
          </div>
        </div>
      </div>
      <script>
        const consoleEl = document.getElementById('console');
        const runsEl = document.getElementById('runs');
        const chipsEl = document.getElementById('chips');
        const timelineEl = document.getElementById('timeline');
        const timelineTitleEl = document.getElementById('timeline_title');
        const dropzoneEl = document.getElementById('dropzone');
        const filePickerEl = document.getElementById('file_picker');
        const uploadListEl = document.getElementById('upload_list');
        let lastSequence = 0;
        let selectedRunId = null;
        let uploadedContexts = [];

        function log(msg) {
          const ts = new Date().toISOString();
          consoleEl.textContent = `[${ts}] ${msg}\n` + consoleEl.textContent;
        }

        async function launchRun() {
          const agentIds = document.getElementById('agent_ids').value
            .split(',').map(v => v.trim()).filter(Boolean);
          const prompt = document.getElementById('prompt').value;
          const shareResults = document.getElementById('share_results').checked;
          const contextFiles = document.getElementById('context_files').value
            .split('\n').map(v => v.trim()).filter(Boolean);
          const inlineContext = document.getElementById('inline_context').value;

          const res = await fetch('/swarm/run', {
            method: 'POST',
            headers: {'content-type': 'application/json'},
            body: JSON.stringify({
              agent_ids: agentIds,
              prompt,
              share_results: shareResults,
              context_files: contextFiles,
              contexts: uploadedContexts,
              inline_context: inlineContext
            })
          });

          const data = await res.json();
          if (res.ok) {
            log(`SWARM RUN STARTED: ${data.run_id}`);
            refreshRuns();
          } else {
            log(`ERROR: ${data.error || 'unknown'}`);
          }
        }

        function renderRuns(runs) {
          const statusMap = {};

          runsEl.innerHTML = runs.map(run => {
            const statusClass = `status-${run.status}`;
            const selectedClass = selectedRunId === run.id ? 'selected' : '';
            const agentStates = run.agent_states || {};
            const results = Object.entries(run.results || {}).map(([id, text]) =>
              `<div><strong>${id}</strong>: ${(text || '').slice(0, 160)}</div>`
            ).join('');

            Object.entries(agentStates).forEach(([agentId, state]) => {
              statusMap[agentId] = state;
            });

            const stateLine = Object.entries(agentStates).map(([agentId, state]) =>
              `<span class="chip ${`status-${state}`}">${agentId}: ${state}</span>`
            ).join(' ');

            return `<div class="run ${selectedClass}" data-run-id="${run.id}">
              <div class="id">${run.id}</div>
              <div class="${statusClass}">status: ${run.status}</div>
              <div>agents: ${(run.agent_ids || []).join(', ')}</div>
              <div>share_results: ${run.share_results}</div>
              <div>started: ${run.started_at || ''}</div>
              ${stateLine ? `<div style="margin-top:6px">${stateLine}</div>` : ''}
              ${results ? `<hr style="border-color:#1d3f1e">${results}` : ''}
            </div>`;
          }).join('');

          chipsEl.innerHTML = Object.entries(statusMap)
            .map(([agentId, state]) => `<span class="chip status-${state}">${agentId}: ${state}</span>`)
            .join('');

          runsEl.querySelectorAll('.run').forEach((node) => {
            node.addEventListener('click', () => {
              selectedRunId = node.getAttribute('data-run-id');
              timelineTitleEl.textContent = `Run Timeline: ${selectedRunId}`;
              refreshRuns();
              fetchTimeline();
            });
          });
        }

        function renderTimeline(events) {
          if (!events.length) {
            timelineEl.textContent = 'No timeline events yet for this run.';
            return;
          }

          timelineEl.innerHTML = events.map((event) => {
            const ts = event.timestamp || '';
            const type = event.type || 'unknown';
            const payload = JSON.stringify(event.payload || {});
            return `<div class="event">
              <div class="etype">${type}</div>
              <div class="ets">${ts}</div>
              <div>${payload}</div>
            </div>`;
          }).join('');
        }

        async function fetchTimeline() {
          if (!selectedRunId) {
            timelineEl.textContent = 'Select a run to inspect event timeline.';
            return;
          }

          const res = await fetch(`/swarm/runs/${encodeURIComponent(selectedRunId)}/events?limit=250`);
          const data = await res.json();

          if (res.ok) {
            renderTimeline(data.events || []);
          }
        }

        async function refreshRuns() {
          const res = await fetch('/swarm/runs?limit=30');
          const data = await res.json();
          if (res.ok) {
            renderRuns(data.runs || []);
          } else {
            log('Failed to fetch runs');
          }
        }

        document.getElementById('launch').addEventListener('click', launchRun);
        document.getElementById('refresh').addEventListener('click', refreshRuns);

        function renderUploadList() {
          if (!uploadedContexts.length) {
            uploadListEl.textContent = 'No uploaded files.';
            return;
          }

          uploadListEl.innerHTML = uploadedContexts
            .map((ctx, idx) => `${idx + 1}. ${ctx.name} (${ctx.mime})`)
            .join('<br/>');
        }

        function fileToContext(file) {
          return new Promise((resolve, reject) => {
            const reader = new FileReader();

            reader.onload = () => {
              try {
                const dataUrl = String(reader.result || '');
                const base64 = dataUrl.split(',')[1] || '';

                resolve({
                  type: 'upload',
                  name: file.name,
                  mime: file.type || 'application/octet-stream',
                  content_base64: base64
                });
              } catch (err) {
                reject(err);
              }
            };

            reader.onerror = reject;
            reader.readAsDataURL(file);
          });
        }

        async function addFiles(files) {
          const contexts = [];

          for (const file of files) {
            try {
              const ctx = await fileToContext(file);
              contexts.push(ctx);
            } catch (_) {}
          }

          uploadedContexts = uploadedContexts.concat(contexts).slice(0, 20);
          renderUploadList();
        }

        dropzoneEl.addEventListener('dragover', (event) => {
          event.preventDefault();
          dropzoneEl.classList.add('dragover');
        });

        dropzoneEl.addEventListener('dragleave', () => {
          dropzoneEl.classList.remove('dragover');
        });

        dropzoneEl.addEventListener('drop', (event) => {
          event.preventDefault();
          dropzoneEl.classList.remove('dragover');
          addFiles(Array.from(event.dataTransfer.files || []));
        });

        filePickerEl.addEventListener('change', (event) => {
          addFiles(Array.from(event.target.files || []));
          filePickerEl.value = '';
        });

        function startEventStream() {
          const source = new EventSource(`/swarm/events?last_sequence=${lastSequence}&duration_ms=20000`);

          source.addEventListener('swarm', (event) => {
            try {
              const data = JSON.parse(event.data);
              lastSequence = Math.max(lastSequence, data.sequence || 0);
              log(`EVENT ${data.type}: ${JSON.stringify(data.payload)}`);
              refreshRuns();

              if (selectedRunId && data.payload && data.payload.run_id === selectedRunId) {
                fetchTimeline();
              }
            } catch (_) {}
          });

          source.onerror = () => {
            source.close();
            setTimeout(startEventStream, 1000);
          };
        }

        refreshRuns();
        setInterval(refreshRuns, 2500);
        setInterval(fetchTimeline, 3000);
        renderUploadList();
        startEventStream();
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
end
