import Config

# Do not include metadata nor timestamps in development logs
config :logger, :console, format: "[$level] $message\n"

config :swarmclaw, Swarmclaw.Tools.Approval,
	prompt_module: Swarmclaw.Tools.Approval.PromptCLI
