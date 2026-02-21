# Architecture Analysis & Redesign for Swarmclaw (Elixir/OTP)

## PHASE 1 - ARCHITECTURAL ANALYSIS

### Core Subsystems (Rust implementation vs BEAM)
- **Agent Loop**: In Rust, this was a massive asynchronous `loop_` managing memory, tools, and message flow.
- **Memory**: Database-backed or file-backed storage for embeddings/conversations.
- **Providers**: The LLM interfaces (OpenAI, Anthropic, etc.).
- **Tools / Skills**: Modular tool calling, requiring secure execution and isolation.
- **Gateway**: HTTP endpoint to handle webhook events (Telegram, Discord) and interactions.
- **Channels**: Abstractions over messaging channels (Telegram, direct).

### Concurrency Boundaries & Ownership
- **Rust**: Uses async/await with `tokio`, heavily utilizing `Arc`, `Mutex`, and `RwLock` for shared state (e.g., config, memory stores, tool registries). Memory is typically passed by reference or clone.
- **Elixir (Redesign)**: No shared mutable state. Every logical entity is a process:
  - Each **Agent** is a `GenServer` that encapsulates its own history and state.
  - **Memory** operations are offloaded to a specific GenServer or handled via ETS for shared reads and persistence.
  - **Tools** run as isolated `Task`s so crashes in a tool do not cascade to the Agent or System.
  - **Providers** are transient processes or connection pools that execute isolated HTTP requests.

### Failure Propagation Map
- **Rust Result**: If an `await` call fails unexpectedly or a task panics, it may crash the executing thread or the entire task loop, terminating the agent unless carefully caught via `catch_unwind`.
- **Elixir Result**:
  - `Tool Task` crashes -> Agent receives `:DOWN` message (can gracefully inform user of tool crash) -> System continues.
  - `Agent` crashes -> `AgentSupervisor` restarts the specific Agent process with latest persisted state -> System continues.
  - `Channel Webhook` fails -> Cowboy drops the HTTP connections -> Other traffic unaffected.

---

## PHASE 2 - SYSTEM REDESIGN FOR OTP

### Proposed OTP Supervision Tree

All processes are structured via a highly resilient tree:

```text
Swarmclaw.Application
├── Swarmclaw.Telemetry (Telemetry supervision/metrics)
├── Swarmclaw.Registry (Registry for Agent lookups by ID)
├── Swarmclaw.StateStore (ETS table owner for configuration/metadata)
├── Swarmclaw.HardwareSupervisor (OS Port isolation for dangerous ops)
├── Swarmclaw.ProviderSupervisor (DynamicSupervisor or Pool for LLM traffic)
├── Swarmclaw.MemorySupervisor (Memory store / SQLite connection manager)
├── Swarmclaw.ChannelSupervisor (DynamicSupervisor for Discord/TG Webhooks)
├── Swarmclaw.AgentSupervisor (DynamicSupervisor for Agent processes)
│     ├── AgentProcess (GenServer with state)
│     └── AgentProcess (GenServer)
├── Swarmclaw.ToolSupervisor (Task.Supervisor for isolated tool execution)
├── Swarmclaw.CronScheduler (Heartbeats and recurrent actions)
└── Swarmclaw.Gateway (Plug.Cowboy HTTP Server)
```

In this architecture, everything is isolated. Message passing connects the gateway to the agents, agents to tools, and agents to memory.

---

## PHASE 3 - IMPLEMENTATION STATUS (2026-02-21)

### Completed in `swarmclaw`
- OTP tree bootstrapped with `Registry`, `DynamicSupervisor`s, `Task.Supervisor`, `Repo`, heartbeat, and Plug/Cowboy gateway.
- Agent loop now separates assistant text from `<tool_call>` envelopes and executes tools asynchronously.
- Tool call parsing aligned with `Swarmclaw-main` XML dispatcher protocol:
  - `<tool_call>{"name":"...","arguments":{...}}</tool_call>`
  - Legacy nested XML fallback is still supported.
- Optional `tool_call_id` is parsed and propagated into `<tool_result ...>` messages.
- Tool result feedback is structured and re-injected to provider prompts (including error status).
- Gateway routing fixed to dispatch via `agent_id` API rather than pid misuse.
- Tool shell execution made cross-platform (Windows `cmd /c`, Unix `sh -c`).
- Added configurable pre-execution tool policy gate (`allow_all`, `allow_list`, `deny_all`) with allow/deny lists.
- Added session-scoped approval manager with decisions (`yes/no/always`), audit logging, and prompt hook strategy.
- Added interactive CLI prompt transport (`PromptCLI`) with channel-aware behavior and injectable input function for tests.
- Channel context now propagates Gateway -> Agent -> Tool Executor, enabling prompt behavior by channel (`cli`, `webhook`, `internal`).
- Approval audit decisions are now persisted in SQLite (`approval_audit_logs`) with a query API for recent history.
- Gateway now exposes `GET /approval/audit?limit=N` to inspect persisted approval decisions as JSON.
- Approval config now supports per-channel overrides (`channel_rules`) for mode/allowlists/prompt behavior.
- Gateway now exposes session operations: `GET /approval/session` and `POST /approval/session/reset`.
- Gateway webhook payload parsing now has provider-specific adapters (Telegram/Discord) with normalized message extraction.
- Tooling observability now emits telemetry for approval decisions and tool execution outcomes (completed/blocked).
- Correlation IDs now propagate from Gateway through Agent/Approval/Tool telemetry and are returned in webhook responses.

### In Progress / Next Parity Targets
- Native tool-call envelope parity end-to-end (provider-native tool schemas + id round-trip for all providers).
- Rich approval UX per channel (webhook/CLI).
- Stronger memory retrieval strategy parity (ranking/semantic recall beyond keyword search).
- Better channel normalization for webhook payloads (Telegram/Discord adapters).
- Broader failure-mode tests for crash isolation and supervisor recovery semantics.
