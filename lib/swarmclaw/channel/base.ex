defmodule Swarmclaw.Channel.Base do
  @moduledoc """
  `use Swarmclaw.Channel.Base` injects standard GenServer boilerplate for channels:

  - Registers in the Registry under {:channel, channel_name()}
  - Handles {:send_message, chat_id, text} casts by calling c:send_message/2
  - Handles {:inbound, payload} casts by calling c:handle_inbound/1
  - Stores opts and default_agent in state

  Channels only need to implement:
    - channel_name/0 (or defchannel name: "telegram")
    - init_state/1 to set up platform-specific state
    - send_message/2 to deliver outbound
    - handle_inbound/1 — parses payload, calls dispatch_to_agent/3
    - (optional) handle_info for polling loops
  """

  defmacro __using__(_opts) do
    quote do
      use GenServer
      @behaviour Swarmclaw.Channel.Behaviour
      require Logger

      import Swarmclaw.Channel.Base, only: [dispatch_to_agent: 3]

      # ---- OTP -----------------------------------------------------------------

      def start_link(opts) do
        name = {:via, Registry, {Swarmclaw.Registry, {:channel, channel_name()}}}
        GenServer.start_link(__MODULE__, opts, name: name)
      end

      @impl GenServer
      def init(opts) do
        Logger.info("[#{channel_name()}] channel starting")
        default_agent = Keyword.get(opts, :default_agent, "default")
        base_state = %{
          channel: channel_name(),
          default_agent: default_agent,
          opts: opts
        }
        case init_state(opts, base_state) do
          {:ok, state} ->
            {:ok, state}
          {:ok, state, extra} ->
            {:ok, state, extra}
          {:error, reason} ->
            {:stop, reason}
        end
      end

      @impl GenServer
      def handle_cast({:send_message, chat_id, text}, state) do
        case send_message(state, chat_id, text) do
          {:ok, new_state} -> {:noreply, new_state}
          {{:error, reason}, new_state} ->
            Logger.error("[#{channel_name()}] send failed to #{chat_id}: #{inspect(reason)}")
            {:noreply, new_state}
        end
      end

      @impl GenServer
      def handle_cast({:inbound, payload}, state) do
        new_state = handle_inbound(payload, state)
        {:noreply, new_state}
      end

      # Default implementations that channels can override
      def init_state(_opts, base_state), do: {:ok, base_state}

      defoverridable [init_state: 2, start_link: 1, init: 1, handle_cast: 2]
    end
  end

  @doc """
  Route a message from a platform user to the configured agent.

  - agent_id: override to a specific agent (uses default if nil)
  - chat_id: the platform chat/user identifier, used for reply routing
  - text: the message text
  """
  def dispatch_to_agent(state, chat_id, text, agent_id \\ nil) do
    target = agent_id || state.default_agent
    context = %{"chat_id" => chat_id, "correlation_id" => chat_id}
    Swarmclaw.Agent.send_message(target, text, state.channel, context)
  end
end
