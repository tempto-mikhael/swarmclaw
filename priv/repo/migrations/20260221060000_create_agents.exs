defmodule Swarmclaw.Repo.Migrations.CreateAgents do
  use Ecto.Migration

  def change do
    create table(:agents, primary_key: false) do
      add :id, :string, primary_key: true
      add :provider, :string, null: false, default: "openrouter"
      add :model, :string
      add :system_prompt, :text, null: false, default: "You are a helpful autonomous agent."
      add :history, :text, null: false, default: "[]"
      add :active, :boolean, null: false, default: true

      timestamps()
    end
  end
end
