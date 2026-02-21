import Config

# Print only warnings and errors during test
config :logger, level: :warning

config :swarmclaw, Swarmclaw.Repo,
  database: Path.expand("../data/swarmclaw_test.db", Path.dirname(__ENV__.file)),
  pool: Ecto.Adapters.SQL.Sandbox

config :swarmclaw, Swarmclaw.Tools.Approval,
  prompt_module: Swarmclaw.Tools.Approval.PromptAutoYes

# Use a different port for tests so they don't conflict with a running dev instance
config :swarmclaw, gateway_port: 4099
