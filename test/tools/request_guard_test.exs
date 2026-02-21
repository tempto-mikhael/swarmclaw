defmodule Swarmclaw.Tools.RequestGuardTest do
  use ExUnit.Case, async: true

  alias Swarmclaw.Tools.RequestGuard

  setup do
    original = Application.get_env(:swarmclaw, RequestGuard)

    on_exit(fn ->
      Application.put_env(:swarmclaw, RequestGuard, original)
    end)

    :ok
  end

  test "allows https URL by default" do
    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      allow_schemes: ["http", "https"],
      allow_private_network: false,
      allow_hosts: :any
    )

    assert :ok = RequestGuard.validate("https://example.com/path")
  end

  test "blocks localhost and RFC1918 hostnames when private network disallowed" do
    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      allow_schemes: ["http", "https"],
      allow_private_network: false,
      allow_hosts: :any
    )

    assert {:error, _} = RequestGuard.validate("http://localhost:4000")
    assert {:error, _} = RequestGuard.validate("http://10.1.2.3")
    assert {:error, _} = RequestGuard.validate("http://192.168.1.10")
    assert {:error, _} = RequestGuard.validate("http://172.20.0.2")
  end

  test "blocks host not present in allowlist" do
    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      allow_schemes: ["http", "https"],
      allow_private_network: false,
      allow_hosts: ["api.example.com"]
    )

    assert {:error, _} = RequestGuard.validate("https://example.com")
  end

  test "allows wildcard allowlist matches" do
    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      allow_schemes: ["http", "https"],
      allow_private_network: false,
      allow_hosts: ["*.example.com"]
    )

    assert :ok = RequestGuard.validate("https://example.com")
    assert :ok = RequestGuard.validate("https://api.example.com/v1")
    assert :ok = RequestGuard.validate("https://sub.api.example.com/v1")
    assert {:error, _} = RequestGuard.validate("https://example.org")
  end

  test "blocks unsupported schemes" do
    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      allow_schemes: ["http", "https"],
      allow_methods: ["GET"],
      allow_ports: [80, 443],
      allow_private_network: false,
      allow_hosts: :any
    )

    assert {:error, _} = RequestGuard.validate("file:///etc/passwd")
  end

  test "blocks URL with port outside allowlist" do
    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      allow_schemes: ["http", "https"],
      allow_methods: ["GET"],
      allow_ports: [80, 443],
      allow_private_network: false,
      allow_hosts: :any,
      enforce_public_dns: false
    )

    assert {:error, _} = RequestGuard.validate("https://8.8.8.8:8443")
  end

  test "allows URL when explicit port is in allowlist" do
    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      allow_schemes: ["http", "https"],
      allow_methods: ["GET"],
      allow_ports: [80, 443, 8443],
      allow_private_network: false,
      allow_hosts: :any,
      enforce_public_dns: false
    )

    assert :ok = RequestGuard.validate("https://8.8.8.8:8443")
  end

  test "allows response content-type on allowlist" do
    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      allow_content_types: ["application/json", "text/plain"]
    )

    assert :ok = RequestGuard.validate_content_type("application/json")
    assert :ok = RequestGuard.validate_content_type("application/json; charset=utf-8")
  end

  test "allows configured HTTP methods and blocks others" do
    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      allow_methods: ["GET"]
    )

    assert :ok = RequestGuard.validate_method("GET")
    assert :ok = RequestGuard.validate_method("get")
    assert {:error, _} = RequestGuard.validate_method("POST")
  end

  test "uses configured request user-agent value" do
    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      request_user_agent: "swarmclaw/test-suite"
    )

    assert RequestGuard.user_agent() == "swarmclaw/test-suite"
  end

  test "blocks response content-type not on allowlist" do
    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      allow_content_types: ["application/json"]
    )

    assert {:error, _} = RequestGuard.validate_content_type("text/html")
    assert {:error, _} = RequestGuard.validate_content_type(nil)
  end

  test "allows small response headers and blocks oversized headers" do
    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      max_response_header_bytes: 64
    )

    assert :ok = RequestGuard.validate_headers([{"content-type", "text/plain"}])

    assert {:error, _} =
             RequestGuard.validate_headers([{"x-long-header", String.duplicate("a", 100)}])
  end

  test "redirects are disabled by default" do
    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true
    )

    refute RequestGuard.allow_redirects?()
  end

  test "effective redirect URL must satisfy allowlist when redirects enabled" do
    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      allow_redirects: true,
      allow_schemes: ["http", "https"],
      allow_private_network: false,
      allow_hosts: ["api.example.com"]
    )

    assert :ok =
             RequestGuard.validate_effective_url(
               "https://api.example.com/start",
               "https://api.example.com/final"
             )

    assert {:error, _} =
             RequestGuard.validate_effective_url(
               "https://api.example.com/start",
               "https://evil.example.net/final"
             )
  end

  test "effective redirect URL validation is skipped when redirects disabled" do
    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      allow_redirects: false,
      allow_hosts: ["api.example.com"]
    )

    assert :ok =
             RequestGuard.validate_effective_url(
               "https://api.example.com/start",
               "https://evil.example.net/final"
             )
  end

  test "public DNS enforcement allows public IP literals and blocks private IP literals" do
    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      enforce_public_dns: true,
      allow_schemes: ["http", "https"],
      allow_private_network: false,
      allow_hosts: :any
    )

    assert :ok = RequestGuard.validate("https://8.8.8.8")
    assert {:error, _} = RequestGuard.validate("http://10.0.0.5")
  end

  test "public DNS enforcement blocks hostnames resolving to private addresses" do
    resolver_fun = fn
      "api.example.com" -> {:ok, [{10, 1, 2, 3}]}
      _ -> {:error, :nxdomain}
    end

    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      enforce_public_dns: true,
      allow_schemes: ["http", "https"],
      allow_private_network: false,
      allow_hosts: ["api.example.com"],
      resolver_fun: resolver_fun
    )

    assert {:error, _} = RequestGuard.validate("https://api.example.com/resource")
  end

  test "public DNS enforcement passes hostnames resolving to public addresses" do
    resolver_fun = fn
      "api.example.com" -> {:ok, [{93, 184, 216, 34}]}
      _ -> {:error, :nxdomain}
    end

    Application.put_env(:swarmclaw, RequestGuard,
      enabled: true,
      enforce_public_dns: true,
      allow_schemes: ["http", "https"],
      allow_private_network: false,
      allow_hosts: ["api.example.com"],
      resolver_fun: resolver_fun
    )

    assert :ok = RequestGuard.validate("https://api.example.com/resource")
  end
end
