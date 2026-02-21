defmodule Swarmclaw.Tools.ApprovalLog do
  use Ecto.Schema
  import Ecto.Changeset

  schema "approval_audit_logs" do
    field :tool_name, :string
    field :arguments_summary, :string
    field :arguments, :map, default: %{}
    field :decision, :string
    field :channel, :string
    field :correlation_id, :string

    timestamps(updated_at: false)
  end

  @doc false
  def changeset(log, attrs) do
    log
    |> cast(attrs, [:tool_name, :arguments_summary, :arguments, :decision, :channel, :correlation_id])
    |> validate_required([:tool_name, :decision, :channel])
  end
end