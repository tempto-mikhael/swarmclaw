# Testing Strategy

Since ZeroClaw in Elixir is built around asynchronous message passing and isolated process supervision, tests focus on mailbox state, supervision behavior, and registry visibility.

## 1. Agent Lifecycle
- Verify agent startup and registration in `Swarmclaw.Registry`.
- Verify sending a message updates history and triggers provider interaction.

## 2. Supervision Recovery
- Kill an agent process and confirm `Swarmclaw.AgentSupervisor` restarts it.
- Validate state and message handling continue after restart.

## 3. Tool Crash Isolation
- Trigger failures in `Swarmclaw.Tools.Executor` tasks.
- Confirm task failures do not crash the owning agent process.

## 4. Distributed Messaging
- Start remote nodes and validate cross-node messaging with `:rpc` and `Node.connect/1`.

## Suggested Test Layout
- `test/agent/*_test.exs`: lifecycle and behavior tests
- `test/tools/*_test.exs`: tool isolation/policy/approval tests
- `test/gateway/*_test.exs`: ingress and endpoint behavior tests
