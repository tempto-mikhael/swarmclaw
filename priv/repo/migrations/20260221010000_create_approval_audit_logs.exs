defmodule Swarmclaw.Repo.Migrations.CreateApprovalAuditLogs do
  use Ecto.Migration

  def change do
    create table(:approval_audit_logs) do
      add :tool_name, :string, null: false
      add :arguments_summary, :text
      add :arguments, :map, default: %{}
      add :decision, :string, null: false
      add :channel, :string, null: false

      timestamps(updated_at: false)
    end

    create index(:approval_audit_logs, [:tool_name])
    create index(:approval_audit_logs, [:channel])
    create index(:approval_audit_logs, [:inserted_at])
  end
end
