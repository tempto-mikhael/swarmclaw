import Config

# Do not print debug messages in production
config :logger, level: :info

config :swarmclaw, Swarmclaw.Repo,
  database: System.get_env("DB_PATH") || "/app/data/memory.db",
  pool_size: 10

config :swarmclaw, Swarmclaw.Tools.Approval,
  prompt_module: Swarmclaw.Tools.Approval.PromptCLI

config :swarmclaw, Swarmclaw.Gateway.Signature,
  enabled: true,
  secret: System.get_env("ZEROCLAW_WEBHOOK_SECRET") || "",
  max_skew_seconds: 300

request_allow_hosts =
  System.get_env("ZEROCLAW_REQUEST_ALLOW_HOSTS", "")
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.reject(&(&1 == ""))

request_allow_content_types =
  System.get_env("ZEROCLAW_REQUEST_ALLOW_CONTENT_TYPES", "application/json,text/plain,text/html")
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.reject(&(&1 == ""))

request_allow_methods =
  System.get_env("ZEROCLAW_REQUEST_ALLOW_METHODS", "GET")
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.map(&String.upcase/1)
  |> Enum.reject(&(&1 == ""))

request_user_agent =
  System.get_env("ZEROCLAW_REQUEST_USER_AGENT", "swarmclaw/0.1 request-tool")

request_allow_ports =
  System.get_env("ZEROCLAW_REQUEST_ALLOW_PORTS", "80,443")
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.map(fn value ->
    case Integer.parse(value) do
      {port, ""} when port > 0 and port <= 65_535 -> port
      _ -> nil
    end
  end)
  |> Enum.reject(&is_nil/1)

request_timeout_ms =
  case Integer.parse(System.get_env("ZEROCLAW_REQUEST_TIMEOUT_MS", "10000")) do
    {value, ""} when value > 0 -> value
    _ -> 10_000
  end

request_max_body_bytes =
  case Integer.parse(System.get_env("ZEROCLAW_REQUEST_MAX_BODY_BYTES", "4000")) do
    {value, ""} when value > 0 -> value
    _ -> 4_000
  end

request_max_response_header_bytes =
  case Integer.parse(System.get_env("ZEROCLAW_REQUEST_MAX_RESPONSE_HEADER_BYTES", "8000")) do
    {value, ""} when value > 0 -> value
    _ -> 8_000
  end

request_allow_redirects =
  case String.downcase(System.get_env("ZEROCLAW_REQUEST_ALLOW_REDIRECTS", "false")) do
    "1" -> true
    "true" -> true
    "yes" -> true
    _ -> false
  end

request_max_redirects =
  case Integer.parse(System.get_env("ZEROCLAW_REQUEST_MAX_REDIRECTS", "3")) do
    {value, ""} when value >= 0 -> value
    _ -> 3
  end

request_enforce_public_dns =
  case String.downcase(System.get_env("ZEROCLAW_REQUEST_ENFORCE_PUBLIC_DNS", "true")) do
    "1" -> true
    "true" -> true
    "yes" -> true
    _ -> false
  end

config :swarmclaw, Swarmclaw.Tools.RequestGuard,
  enabled: true,
  allow_schemes: ["http", "https"],
  allow_methods: request_allow_methods,
  allow_ports: request_allow_ports,
  allow_private_network: false,
  enforce_public_dns: request_enforce_public_dns,
  allow_hosts: request_allow_hosts,
  allow_content_types: request_allow_content_types,
  request_user_agent: request_user_agent,
  allow_redirects: request_allow_redirects,
  max_redirects: request_max_redirects,
  timeout_ms: request_timeout_ms,
  max_response_header_bytes: request_max_response_header_bytes,
  max_body_bytes: request_max_body_bytes
