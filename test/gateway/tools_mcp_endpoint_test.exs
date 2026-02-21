defmodule Swarmclaw.Gateway.ToolsAndMCPEndpointTest do
  use ExUnit.Case, async: false
  import Plug.Test

  alias Swarmclaw.Gateway.Endpoint

  setup do
    original_signature = Application.get_env(:swarmclaw, Swarmclaw.Gateway.Signature)

    on_exit(fn ->
      Application.put_env(:swarmclaw, Swarmclaw.Gateway.Signature, original_signature)
    end)

    Application.put_env(:swarmclaw, Swarmclaw.Gateway.Signature,
      enabled: false,
      secret: "",
      max_skew_seconds: 300
    )

    :ok
  end

  describe "GET /tools" do
    test "returns JSON with tools array and count" do
      conn =
        :get
        |> conn("/tools")
        |> Endpoint.call([])

      assert conn.status == 200
      assert [content_type | _] = Plug.Conn.get_resp_header(conn, "content-type")
      assert String.starts_with?(content_type, "application/json")

      payload = Jason.decode!(conn.resp_body)
      assert is_list(payload["tools"])
      assert is_integer(payload["count"])
      assert payload["count"] == length(payload["tools"])
      assert payload["count"] >= 13
    end

    test "each tool in the response has function schema shape" do
      conn =
        :get
        |> conn("/tools")
        |> Endpoint.call([])

      payload = Jason.decode!(conn.resp_body)

      for tool <- payload["tools"] do
        assert tool["type"] == "function"
        assert is_binary(tool["function"]["name"])
        assert is_binary(tool["function"]["description"])
        assert is_map(tool["function"]["parameters"])
      end
    end

    test "includes key tools like web_search, spawn, mcp_call" do
      conn =
        :get
        |> conn("/tools")
        |> Endpoint.call([])

      payload = Jason.decode!(conn.resp_body)
      names = Enum.map(payload["tools"], fn t -> t["function"]["name"] end)

      assert "web_search" in names
      assert "web_fetch" in names
      assert "spawn" in names
      assert "mcp_call" in names
      assert "mcp_list" in names
    end
  end

  describe "GET /mcp/servers" do
    test "returns JSON with servers array" do
      conn =
        :get
        |> conn("/mcp/servers")
        |> Endpoint.call([])

      assert conn.status == 200
      assert [content_type | _] = Plug.Conn.get_resp_header(conn, "content-type")
      assert String.starts_with?(content_type, "application/json")

      payload = Jason.decode!(conn.resp_body)
      assert is_list(payload["servers"])
    end

    test "returns empty servers list when no MCP servers configured" do
      conn =
        :get
        |> conn("/mcp/servers")
        |> Endpoint.call([])

      payload = Jason.decode!(conn.resp_body)
      assert payload["servers"] == []
    end
  end
end
