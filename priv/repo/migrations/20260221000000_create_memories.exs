defmodule Swarmclaw.Repo.Migrations.CreateMemories do
  use Ecto.Migration

  def change do
    create table(:memories) do
      add :agent_id, :string, null: false
      add :content, :text, null: false
      add :metadata, :map, default: %{}
      add :relevance_score, :float, default: 1.0

      timestamps()
    end

    create index(:memories, [:agent_id])
  end
end
