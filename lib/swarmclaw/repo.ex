defmodule Swarmclaw.Repo do
  use Ecto.Repo,
    otp_app: :swarmclaw,
    adapter: Ecto.Adapters.SQLite3
end
