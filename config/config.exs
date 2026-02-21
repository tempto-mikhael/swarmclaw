import Config

# Configures ELixir's Logger
config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id, :agent_id]

# Configures the Repo
config :swarmclaw, Swarmclaw.Repo,
  database: Path.expand("../data/swarmclaw_dev.db", Path.dirname(__ENV__.file)),
  pool_size: 5,
  stacktrace: true,
  show_sensitive_data_on_connection_error: false

# Bind Gateway to loopback for desktop+tunnel mode (Option B)
config :swarmclaw, :gateway_ip, {127, 0, 0, 1}

config :swarmclaw, ecto_repos: [Swarmclaw.Repo]

config :swarmclaw, Swarmclaw.Tools.Policy,
  mode: :allow_all,
  allow: [],
  deny: []

config :swarmclaw, Swarmclaw.Tools.ShellGuard,
  enabled: true,
  allow_commands: ~w(echo ls pwd cat dir whoami),
  max_length: 512,
  timeout_ms: 10_000,
  max_output_bytes: 8_000

config :swarmclaw, Swarmclaw.Tools.RequestGuard,
  enabled: true,
  allow_schemes: ["http", "https"],
  allow_methods: ["GET"],
  allow_ports: [80, 443],
  allow_private_network: false,
  enforce_public_dns: false,
  allow_hosts: :any,
  allow_content_types: ["text/plain", "text/html", "application/json"],
  request_user_agent: "swarmclaw/0.1 request-tool",
  allow_redirects: false,
  max_redirects: 3,
  timeout_ms: 10_000,
  max_response_header_bytes: 8_000,
  max_body_bytes: 4_000

config :swarmclaw, Swarmclaw.Tools.Approval,
  mode: :supervised,
  auto_approve: [],
  always_ask: [],
  prompt_module: Swarmclaw.Tools.Approval.PromptAutoYes,
  channel_rules: %{}

config :swarmclaw, Swarmclaw.Gateway.Signature,
  enabled: false,
  secret: "",
  max_skew_seconds: 300

config :swarmclaw, Swarmclaw.Provider,
  timeout_ms: 20_000,
  retries: 2,
  retry_backoff_ms: 300

# ---- Chat Channel Configuration -------------------------------------------
# Enable channels by setting enabled: true and supplying credentials.
# See each channel module's @moduledoc for full option reference.
config :swarmclaw, :channels,
  telegram: [
    enabled: false,
    bot_token: System.get_env("TELEGRAM_BOT_TOKEN") || "",
    default_agent: "default",
    mode: :polling,          # :polling | :webhook
    allow_from: [],
    poll_timeout: 30
  ],
  discord: [
    enabled: false,
    bot_token: System.get_env("DISCORD_BOT_TOKEN") || "",
    public_key: System.get_env("DISCORD_PUBLIC_KEY"),
    default_agent: "default",
    allow_from: [],
    command_prefix: "!"
  ],
  slack: [
    enabled: false,
    bot_token: System.get_env("SLACK_BOT_TOKEN") || "",
    signing_secret: System.get_env("SLACK_SIGNING_SECRET") || "",
    default_agent: "default",
    allow_from: [],
    bot_user_id: System.get_env("SLACK_BOT_USER_ID")
  ],
  email: [
    enabled: false,
    consent_granted: false,   # must be true to enable
    imap_host: System.get_env("EMAIL_IMAP_HOST") || "",
    imap_port: 993,
    imap_ssl: true,
    smtp_host: System.get_env("EMAIL_SMTP_HOST") || "",
    smtp_port: 587,
    smtp_ssl: false,
    username: System.get_env("EMAIL_USERNAME") || "",
    password: System.get_env("EMAIL_PASSWORD") || "",
    from_name: "Swarmclaw",
    default_agent: "default",
    allow_from: [],
    poll_interval_ms: 30_000
  ],
  feishu: [
    enabled: false,
    app_id: System.get_env("FEISHU_APP_ID") || "",
    app_secret: System.get_env("FEISHU_APP_SECRET") || "",
    verification_token: System.get_env("FEISHU_VERIFICATION_TOKEN") || "",
    default_agent: "default",
    allow_from: []
  ],
  dingtalk: [
    enabled: false,
    access_token: System.get_env("DINGTALK_ACCESS_TOKEN") || "",
    secret: System.get_env("DINGTALK_SECRET") || "",
    webhook_url: System.get_env("DINGTALK_WEBHOOK_URL") || "",
    default_agent: "default",
    allow_from: []
  ],
  whatsapp: [
    enabled: false,
    phone_number_id: System.get_env("WHATSAPP_PHONE_NUMBER_ID") || "",
    access_token: System.get_env("WHATSAPP_ACCESS_TOKEN") || "",
    verify_token: System.get_env("WHATSAPP_VERIFY_TOKEN") || "",
    default_agent: "default",
    allow_from: []
  ],
  qq: [
    enabled: false,
    base_url: System.get_env("QQ_ONEBOT_URL") || "http://localhost:5700",
    access_token: System.get_env("QQ_ACCESS_TOKEN") || "",
    default_agent: "default",
    allow_from: [],
    allow_group: true
  ],
  mattermost: [
    enabled: false,
    url: System.get_env("MATTERMOST_URL") || "",
    bot_token: System.get_env("MATTERMOST_BOT_TOKEN") || "",
    outgoing_webhook_token: System.get_env("MATTERMOST_WEBHOOK_TOKEN") || "",
    default_agent: "default",
    allow_from: []
  ]

# ---- Filesystem Tool Configuration ----------------------------------------
config :swarmclaw, Swarmclaw.Tools.FileGuard,
  workspace_dir: System.get_env("ZEROCLAW_WORKSPACE_DIR") || "",
  max_read_bytes: 256_000,
  max_write_bytes: 512_000

# ---- MCP (Model Context Protocol) Configuration ---------------------------
# Define MCP tool servers here. Supports stdio (command) and HTTP (url) transports.
# Example:
#   config :swarmclaw, Swarmclaw.Tools.MCP,
#     servers: %{
#       "filesystem" => %{command: "npx", args: ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"]},
#       "remote"     => %{url: "http://localhost:8080/mcp", headers: %{}}
#     }
config :swarmclaw, Swarmclaw.Tools.MCP,
  servers: %{}

# ---- OpenRouter Universal Provider ----------------------------------------
# Single API key → 100+ LLM models from all major providers.
# Set OPENROUTER_API_KEY and optionally choose a default model.
config :swarmclaw, Swarmclaw.Provider.OpenRouter,
  api_key: System.get_env("OPENROUTER_API_KEY"),
  default_model: "nvidia/nemotron-nano-9b-v2:free",
  site_url: "https://swarmclaw.dev",
  app_name: "swarmclaw"

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
