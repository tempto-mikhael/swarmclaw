defmodule Swarmclaw.Memory.Schema do
  use Ecto.Schema
  import Ecto.Changeset

  schema "memories" do
    field :agent_id, :string
    field :content, :string
    field :metadata, :map, default: %{}
    field :relevance_score, :float, default: 1.0

    timestamps()
  end

  @doc false
  def changeset(memory, attrs) do
    memory
    |> cast(attrs, [:agent_id, :content, :metadata, :relevance_score])
    |> validate_required([:agent_id, :content])
  end
end
