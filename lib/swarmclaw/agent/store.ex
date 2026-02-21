defmodule Swarmclaw.Agent.Store do
  @moduledoc """
  Persistence layer for agents. Saves agent configuration and conversation
  history to SQLite so agents survive restarts.
  """
  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query
  require Logger

  @primary_key {:id, :string, autogenerate: false}
  schema "agents" do
    field :provider, :string, default: "openrouter"
    field :model, :string
    field :system_prompt, :string, default: "You are a helpful autonomous agent."
    field :history, :string, default: "[]"
    field :active, :boolean, default: true

    timestamps()
  end

  @doc "Insert or update an agent record."
  def save_agent(agent_id, attrs) do
    try do
      case Swarmclaw.Repo.get(__MODULE__, agent_id) do
        nil ->
          %__MODULE__{id: agent_id}
          |> changeset(attrs)
          |> Swarmclaw.Repo.insert()

        existing ->
          existing
          |> changeset(attrs)
          |> Swarmclaw.Repo.update()
      end
    rescue
      e ->
        Logger.warning("Agent.Store: failed to save agent #{agent_id}: #{Exception.message(e)}")
        {:error, :db_unavailable}
    end
  end

  @doc "Persist the current history for an agent."
  def save_history(agent_id, history) when is_list(history) do
    try do
      encoded = encode_history(history)

      case Swarmclaw.Repo.get(__MODULE__, agent_id) do
        nil -> :ok
        record ->
          record
          |> changeset(%{history: encoded})
          |> Swarmclaw.Repo.update()
      end
    rescue
      e ->
        Logger.warning("Agent.Store: failed to save history for #{agent_id}: #{Exception.message(e)}")
        {:error, :db_unavailable}
    end
  end

  @doc "Mark an agent as inactive (soft delete)."
  def mark_deleted(agent_id) do
    try do
      case Swarmclaw.Repo.get(__MODULE__, agent_id) do
        nil -> :ok
        record ->
          record
          |> changeset(%{active: false})
          |> Swarmclaw.Repo.update()
      end
    rescue
      e ->
        Logger.warning("Agent.Store: failed to mark deleted #{agent_id}: #{Exception.message(e)}")
        {:error, :db_unavailable}
    end
  end

  @doc "Load all active agents for restoration on startup."
  def list_active do
    try do
      __MODULE__
      |> where([a], a.active == true)
      |> Swarmclaw.Repo.all()
      |> Enum.map(&decode_agent/1)
    rescue
      e ->
        Logger.warning("Agent.Store: failed to load agents: #{Exception.message(e)}")
        []
    end
  end

  @doc "Resolve a provider name string to the corresponding module atom."
  def resolve_provider(name) do
    case String.downcase(to_string(name)) do
      "gemini" -> Swarmclaw.Provider.Gemini
      "openai" -> Swarmclaw.Provider.OpenAI
      "anthropic" -> Swarmclaw.Provider.Anthropic
      "openrouter" -> Swarmclaw.Provider.OpenRouter
      mod_name ->
        # Handle stored module names like "Elixir.Swarmclaw.Provider.OpenRouter"
        try do
          String.to_existing_atom(mod_name)
        rescue
          _ -> Swarmclaw.Provider.OpenRouter
        end
    end
  end

  @doc "Convert a provider module to a short name for storage."
  def provider_to_name(mod) when is_atom(mod) do
    case mod do
      Swarmclaw.Provider.Gemini -> "gemini"
      Swarmclaw.Provider.OpenAI -> "openai"
      Swarmclaw.Provider.Anthropic -> "anthropic"
      Swarmclaw.Provider.OpenRouter -> "openrouter"
      other -> Atom.to_string(other)
    end
  end

  # -- Private --

  defp changeset(record, attrs) do
    record
    |> cast(attrs, [:provider, :model, :system_prompt, :history, :active])
    |> validate_required([:provider, :system_prompt])
  end

  defp decode_agent(%__MODULE__{} = record) do
    %{
      id: record.id,
      provider: record.provider,
      provider_mod: resolve_provider(record.provider),
      model: record.model,
      system_prompt: record.system_prompt,
      history: decode_history(record.history),
      active: record.active
    }
  end

  @doc false
  def encode_history(history) when is_list(history) do
    history
    |> Enum.map(fn
      {:user, msg} -> %{"role" => "user", "content" => msg}
      {:assistant, msg} -> %{"role" => "assistant", "content" => msg}
      {:system, msg} -> %{"role" => "system", "content" => msg}
      other -> %{"role" => "system", "content" => inspect(other)}
    end)
    |> Jason.encode!()
  end

  @doc false
  def decode_history(nil), do: []
  def decode_history(""), do: []
  def decode_history("[]"), do: []

  def decode_history(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, list} when is_list(list) ->
        Enum.map(list, fn
          %{"role" => "user", "content" => c} -> {:user, c}
          %{"role" => "assistant", "content" => c} -> {:assistant, c}
          %{"role" => "system", "content" => c} -> {:system, c}
          _ -> {:system, ""}
        end)

      _ ->
        Logger.warning("Failed to decode agent history JSON, starting fresh")
        []
    end
  end
end
