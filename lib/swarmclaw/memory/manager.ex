defmodule Swarmclaw.Memory.Manager do
  @moduledoc """
  Redesign of the memory backend using SQLite (Ecto).
  Agents do not block on DB requests directly, they cast
  messages here.
  """
  use GenServer
  require Logger
  import Ecto.Query

  alias Swarmclaw.Repo
  alias Swarmclaw.Memory.Schema, as: MemorySchema

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  # --- Client API ---

  @doc "Asynchronous write (Agent doesn't block)"
  def store(agent_id, content, metadata \\ %{}) do
    GenServer.cast(__MODULE__, {:store, agent_id, content, metadata})
  end

  @doc "Synchronous read (Agent needs this data *now*)"
  def retrieve(agent_id, query, limit \\ 5) do
    GenServer.call(__MODULE__, {:retrieve, agent_id, query, limit})
  end
  
  @doc "Periodic hygiene task triggers this"
  def compact(agent_id) do
    GenServer.cast(__MODULE__, {:compact, agent_id})
  end

  # --- Server Callbacks ---

  @impl true
  def init(_opts) do
    Logger.info("Memory Manager initialized.")
    # Read-through cache table for extreme performance
    :ets.new(:memory_cache, [:named_table, :public, read_concurrency: true])
    {:ok, %{}}
  end

  @impl true
  def handle_cast({:store, agent_id, content, metadata}, state) do
    Logger.debug("Storing memory for Agent #{agent_id}")
    
    %MemorySchema{}
    |> MemorySchema.changeset(%{
      agent_id: agent_id,
      content: content,
      metadata: metadata,
      relevance_score: 1.0
    })
    |> Repo.insert()
    
    # Store in memory cache with timestamp
    :ets.insert(:memory_cache, {{agent_id, System.system_time(:millisecond)}, content, metadata})
    
    {:noreply, state}
  end

  @impl true
  def handle_cast({:compact, agent_id}, state) do
    # Placeholder: In a real system, invoke a tool or background task 
    # to combine old DB rows using an LLM.
    Logger.info("Compacting memory for Agent #{agent_id}")
    {:noreply, state}
  end

  @impl true
  def handle_call({:retrieve, agent_id, query, limit}, _from, state) do
    # Fetch from SQLite DB via Ecto using ILIKE for basic keyword search
    # (Or vector search if using an extension like sqlite-vss)
    search = "%#{query}%"
    
    queryable = from m in MemorySchema,
      where: m.agent_id == ^agent_id and ilike(m.content, ^search),
      order_by: [desc: m.relevance_score, desc: m.inserted_at],
      limit: ^limit

    results = Repo.all(queryable)
              |> Enum.map(&(%{content: &1.content, metadata: &1.metadata}))
              
    {:reply, {:ok, results}, state}
  end
end
