defmodule Swarmclaw.Repo.Migrations.AddCorrelationIdToApprovalAuditLogs do
  use Ecto.Migration

  def change do
    alter table(:approval_audit_logs) do
      add :correlation_id, :string
    end

    create index(:approval_audit_logs, [:correlation_id])
  end
end
