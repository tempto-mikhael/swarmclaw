defmodule Swarmclaw.Gateway.EndpointTest do
  use ExUnit.Case, async: false
  import Plug.Conn
  import Plug.Test

  alias Swarmclaw.Gateway.Endpoint
  alias Swarmclaw.Tools.Approval

  defmodule EndpointTestProvider do
    @behaviour Swarmclaw.Provider

    @impl true
    def predict(_system_prompt, _history, _opts \\ []), do: {:ok, "ok"}

    @impl true
    def predict_stream(_system_prompt, _history, _opts \\ []), do: []
  end

  setup do
    original = Application.get_env(:swarmclaw, Approval)
    original_signature = Application.get_env(:swarmclaw, Swarmclaw.Gateway.Signature)

    on_exit(fn ->
      Application.put_env(:swarmclaw, Approval, original)
      Application.put_env(:swarmclaw, Swarmclaw.Gateway.Signature, original_signature)
      :ok = Approval.reset_session()
    end)

    Application.put_env(:swarmclaw, Swarmclaw.Gateway.Signature,
      enabled: false,
      secret: "",
      max_skew_seconds: 300
    )

    Application.put_env(:swarmclaw, Approval,
      mode: :full,
      auto_approve: [],
      always_ask: [],
      prompt_module: Approval.PromptAutoYes
    )

    :ok = Approval.reset_session()
    :ok
  end

  test "GET /approval/audit returns JSON entries" do
    assert :ok = Approval.approve("shell", %{"command" => "echo audit"}, "test")

    conn =
      :get
      |> conn("/approval/audit?limit=5")
      |> Endpoint.call([])

    assert conn.status == 200
    assert [content_type | _] = get_resp_header(conn, "content-type")
    assert String.starts_with?(content_type, "application/json")

    payload = Jason.decode!(conn.resp_body)
    assert is_list(payload["entries"])
    assert Enum.any?(payload["entries"], fn entry -> entry["tool_name"] == "shell" end)
  end

  test "approval session endpoints return allowlist and support reset" do
    Application.put_env(:swarmclaw, Approval,
      mode: :supervised,
      auto_approve: [],
      always_ask: ["shell"],
      prompt_module: Approval.PromptCLI,
      prompt_input_fun: fn _prompt -> "always" end
    )

    :ok = Approval.reset_session()
    assert :ok = Approval.approve("shell", %{"command" => "echo x"}, "cli")

    conn_show =
      :get
      |> conn("/approval/session")
      |> Endpoint.call([])

    assert conn_show.status == 200
    payload_show = Jason.decode!(conn_show.resp_body)
    assert Enum.member?(payload_show["allowlist"], "shell")

    conn_reset =
      :post
      |> conn("/approval/session/reset", "")
      |> Endpoint.call([])

    assert conn_reset.status == 200

    conn_after =
      :get
      |> conn("/approval/session")
      |> Endpoint.call([])

    payload_after = Jason.decode!(conn_after.resp_body)
    assert payload_after["allowlist"] == []
  end

  test "POST /webhook/:agent_id accepts telegram shaped payload for registered agent" do
    agent_id = "endpoint_webhook_agent"

    {:ok, _pid} =
      DynamicSupervisor.start_child(
        Swarmclaw.AgentSupervisor,
        {Swarmclaw.Agent, id: agent_id, provider: EndpointTestProvider}
      )

    conn =
      :post
      |> conn("/webhook/#{agent_id}", ~s({"update_id":1,"message":{"text":"hello webhook"}}))
      |> put_req_header("content-type", "application/json")
      |> Endpoint.call([])

    assert conn.status == 200
    assert conn.resp_body == "Accepted"
    assert [cid | _] = get_resp_header(conn, "x-correlation-id")
    assert is_binary(cid) and String.starts_with?(cid, "wh-")
  end

  test "POST /webhook/:agent_id preserves incoming x-correlation-id header" do
    agent_id = "endpoint_webhook_agent_cid"

    {:ok, _pid} =
      DynamicSupervisor.start_child(
        Swarmclaw.AgentSupervisor,
        {Swarmclaw.Agent, id: agent_id, provider: EndpointTestProvider}
      )

    conn =
      :post
      |> conn("/webhook/#{agent_id}", ~s({"message":{"text":"hello webhook"}}))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-correlation-id", "req-123")
      |> Endpoint.call([])

    assert conn.status == 200
    assert ["req-123" | _] = get_resp_header(conn, "x-correlation-id")
  end

  test "POST /webhook/:agent_id rejects invalid signature when verification enabled" do
    agent_id = "endpoint_webhook_sig_reject"

    {:ok, _pid} =
      DynamicSupervisor.start_child(
        Swarmclaw.AgentSupervisor,
        {Swarmclaw.Agent, id: agent_id, provider: EndpointTestProvider}
      )

    Application.put_env(:swarmclaw, Swarmclaw.Gateway.Signature,
      enabled: true,
      secret: "test-secret",
      max_skew_seconds: 300
    )

    conn =
      :post
      |> conn("/webhook/#{agent_id}", ~s({"message":{"text":"hello webhook"}}))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-zc-timestamp", Integer.to_string(DateTime.utc_now() |> DateTime.to_unix()))
      |> put_req_header("x-zc-signature", "deadbeef")
      |> Endpoint.call([])

    assert conn.status == 401
    assert conn.resp_body == "Unauthorized"
  end

  test "POST /webhook/:agent_id accepts valid signature when verification enabled" do
    agent_id = "endpoint_webhook_sig_accept"
    body = ~s({"message":{"text":"hello webhook"}})
    timestamp = Integer.to_string(DateTime.utc_now() |> DateTime.to_unix())

    {:ok, _pid} =
      DynamicSupervisor.start_child(
        Swarmclaw.AgentSupervisor,
        {Swarmclaw.Agent, id: agent_id, provider: EndpointTestProvider}
      )

    secret = "test-secret"

    Application.put_env(:swarmclaw, Swarmclaw.Gateway.Signature,
      enabled: true,
      secret: secret,
      max_skew_seconds: 300
    )

    signature =
      :crypto.mac(:hmac, :sha256, secret, timestamp <> "." <> body)
      |> Base.encode16(case: :lower)

    conn =
      :post
      |> conn("/webhook/#{agent_id}", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-zc-timestamp", timestamp)
      |> put_req_header("x-zc-signature", signature)
      |> Endpoint.call([])

    assert conn.status == 200
    assert conn.resp_body == "Accepted"
  end

  test "GET /swarm returns futuristic HTML dashboard" do
    conn =
      :get
      |> conn("/swarm")
      |> Endpoint.call([])

    assert conn.status == 200
    assert [content_type | _] = get_resp_header(conn, "content-type")
    assert String.starts_with?(content_type, "text/html")
    assert String.contains?(conn.resp_body, "Swarm Operations Console")
  end

  test "POST /swarm/run starts a swarm run" do
    body = Jason.encode!(%{agent_ids: ["s1", "s2", "s3"], prompt: "analyze", share_results: false})

    conn =
      :post
      |> conn("/swarm/run", body)
      |> put_req_header("content-type", "application/json")
      |> Endpoint.call([])

    assert conn.status == 200
    payload = Jason.decode!(conn.resp_body)
    assert payload["status"] == "ok"
    assert is_binary(payload["run_id"])
  end

  test "GET /swarm/events returns event-stream response" do
    conn =
      :get
      |> conn("/swarm/events?last_sequence=0&duration_ms=5")
      |> Endpoint.call([])

    assert conn.status == 200
    assert [content_type | _] = get_resp_header(conn, "content-type")
    assert String.starts_with?(content_type, "text/event-stream")
  end

  test "GET /swarm/runs/:run_id/events returns timeline events for run" do
    run_body = Jason.encode!(%{agent_ids: ["r1", "r2", "r3"], prompt: "timeline", share_results: false})

    run_conn =
      :post
      |> conn("/swarm/run", run_body)
      |> put_req_header("content-type", "application/json")
      |> Endpoint.call([])

    assert run_conn.status == 200
    run_payload = Jason.decode!(run_conn.resp_body)
    run_id = run_payload["run_id"]

    timeline_conn =
      :get
      |> conn("/swarm/runs/#{run_id}/events?limit=100")
      |> Endpoint.call([])

    assert timeline_conn.status == 200
    timeline_payload = Jason.decode!(timeline_conn.resp_body)
    assert timeline_payload["run_id"] == run_id
    assert is_list(timeline_payload["events"])
    assert Enum.any?(timeline_payload["events"], fn e -> e["type"] == "run_started" end)
  end

  test "POST /swarm/run accepts context files and inline context" do
    tmp_file = Path.join(System.tmp_dir!(), "swarm_endpoint_ctx.csv")
    File.write!(tmp_file, "k,v\na,1\n")

    uploaded_context = %{
      "type" => "upload",
      "name" => "inline.csv",
      "mime" => "text/csv",
      "content_base64" => Base.encode64("c1,c2\n1,2\n")
    }

    body =
      Jason.encode!(%{
        agent_ids: ["ctx-a", "ctx-b", "ctx-c"],
        prompt: "with context",
        share_results: false,
        context_files: [tmp_file],
        contexts: [uploaded_context],
        inline_context: "inline note"
      })

    run_conn =
      :post
      |> conn("/swarm/run", body)
      |> put_req_header("content-type", "application/json")
      |> Endpoint.call([])

    assert run_conn.status == 200
    run_payload = Jason.decode!(run_conn.resp_body)
    run_id = run_payload["run_id"]

    status_conn =
      :get
      |> conn("/swarm/runs/#{run_id}")
      |> Endpoint.call([])

    assert status_conn.status == 200
    status_payload = Jason.decode!(status_conn.resp_body)
    context_meta = status_payload["run"]["context_meta"]
    assert context_meta["count"] >= 1
  end
end
