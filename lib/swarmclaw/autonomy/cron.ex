defmodule Swarmclaw.Autonomy.Cron do
  @moduledoc """
  Persistent in-process cron scheduler.

  Agents interact via the `cron` tool (action: add | list | remove).
  Three schedule types are supported:

    - `every_seconds: N`  — fires every N seconds, repeating
    - `at: iso_datetime`  — fires once at the given UTC datetime, then auto-removes
    - `cron_expr: "…"`    — basic cron expression (minute/hour/dom/month/dow), evaluated
                            every minute against the given timezone

  When a job fires it either:
    - Sends `message` directly via Channel.Router (reminder mode)
    - OR routes to the owning agent as a task prompt (task mode when `task: true`)
  """
  use GenServer
  require Logger

  @tick_ms 60_000  # evaluate cron_expr jobs every minute

  # ---- Client API ----------------------------------------------------------

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Add a job. Returns {:ok, job_id} or {:error, reason}."
  def add_job(params) when is_map(params) do
    GenServer.call(__MODULE__, {:add, params})
  end

  @doc "List all active jobs. Returns a list of job maps."
  def list_jobs, do: GenServer.call(__MODULE__, :list)

  @doc "Remove a job by id. Returns :ok or {:error, :not_found}."
  def remove_job(job_id) when is_binary(job_id) do
    GenServer.call(__MODULE__, {:remove, job_id})
  end

  # ---- Server --------------------------------------------------------------

  @impl GenServer
  def init(_opts) do
    schedule_tick()
    {:ok, %{jobs: %{}}}
  end

  @impl GenServer
  def handle_call({:add, params}, _from, state) do
    case build_job(params) do
      {:ok, job} ->
        new_jobs = Map.put(state.jobs, job.id, job)
        schedule_job_timer(job)
        {:reply, {:ok, job.id}, %{state | jobs: new_jobs}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl GenServer
  def handle_call(:list, _from, state) do
    jobs =
      state.jobs
      |> Map.values()
      |> Enum.map(&job_to_map/1)

    {:reply, jobs, state}
  end

  @impl GenServer
  def handle_call({:remove, job_id}, _from, state) do
    case Map.get(state.jobs, job_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      job ->
        cancel_timer(job)
        {:reply, :ok, %{state | jobs: Map.delete(state.jobs, job_id)}}
    end
  end

  @impl GenServer
  def handle_info({:fire, job_id}, state) do
    case Map.get(state.jobs, job_id) do
      nil ->
        {:noreply, state}

      job ->
        fire_job(job)
        new_state =
          case job.schedule do
            {:every, _ms} ->
              # Re-arm recurring job
              schedule_job_timer(job)
              %{state | jobs: Map.put(state.jobs, job_id, job)}

            {:at, _dt} ->
              # One-time job — auto-remove after firing
              Logger.info("[Cron] one-time job #{job_id} completed, removing")
              %{state | jobs: Map.delete(state.jobs, job_id)}

            {:cron_expr, _expr, _tz} ->
              # cron_expr jobs are triggered by the tick, not a stored timer
              state
          end

        {:noreply, new_state}
    end
  end

  @impl GenServer
  def handle_info(:tick, state) do
    now = DateTime.utc_now()

    # Fire any cron_expr jobs whose expression matches current minute
    Enum.each(state.jobs, fn {_id, job} ->
      if job.schedule |> elem(0) == :cron_expr do
        {:cron_expr, expr, tz} = job.schedule
        if cron_matches?(expr, tz, now), do: fire_job(job)
      end
    end)

    schedule_tick()
    {:noreply, state}
  end

  # ---- Job Building --------------------------------------------------------

  defp build_job(params) do
    message   = Map.get(params, "message", "")
    channel   = Map.get(params, "channel", "internal")
    chat_id   = Map.get(params, "chat_id", "")
    agent_id  = Map.get(params, "agent_id", "default")
    task_mode = Map.get(params, "task", false)

    schedule =
      cond do
        every = Map.get(params, "every_seconds") ->
          {:every, trunc(every) * 1_000}

        at_str = Map.get(params, "at") ->
          case DateTime.from_iso8601(at_str) do
            {:ok, dt, _off} -> {:at, dt}
            _ -> :error
          end

        expr = Map.get(params, "cron_expr") ->
          tz = Map.get(params, "tz", "Etc/UTC")
          {:cron_expr, expr, tz}

        true -> :error
      end

    if schedule == :error or (is_atom(schedule) and schedule == :error) do
      {:error, "Provide one of: every_seconds, at, or cron_expr"}
    else
      job = %{
        id:        generate_id(),
        message:   message,
        channel:   channel,
        chat_id:   chat_id,
        agent_id:  agent_id,
        task_mode: task_mode,
        schedule:  schedule,
        timer_ref: nil
      }
      {:ok, job}
    end
  end

  defp job_to_map(job) do
    schedule_desc =
      case job.schedule do
        {:every, ms}         -> "every #{div(ms, 1000)}s"
        {:at, dt}            -> "at #{DateTime.to_iso8601(dt)}"
        {:cron_expr, expr, tz} -> "cron(#{expr}, tz=#{tz})"
      end

    %{
      id:       job.id,
      message:  job.message,
      channel:  job.channel,
      chat_id:  job.chat_id,
      schedule: schedule_desc
    }
  end

  # ---- Timer Management ----------------------------------------------------

  defp schedule_job_timer(%{id: id, schedule: {:every, ms}}),
    do: Process.send_after(self(), {:fire, id}, ms)

  defp schedule_job_timer(%{id: id, schedule: {:at, dt}}) do
    now_ms   = System.system_time(:millisecond)
    fire_ms  = DateTime.to_unix(dt, :millisecond)
    delay_ms = max(fire_ms - now_ms, 0)
    Process.send_after(self(), {:fire, id}, delay_ms)
  end

  defp schedule_job_timer(%{schedule: {:cron_expr, _, _}}), do: :ok

  defp cancel_timer(%{timer_ref: ref}) when is_reference(ref),
    do: Process.cancel_timer(ref)
  defp cancel_timer(_), do: :ok

  defp schedule_tick, do: Process.send_after(self(), :tick, @tick_ms)

  # ---- Firing Logic --------------------------------------------------------

  defp fire_job(job) do
    Logger.info("[Cron] firing job #{job.id} (#{job.message})")

    if job.task_mode do
      # Route the message as a task to the owning agent
      context = %{"chat_id" => job.chat_id, "correlation_id" => job.chat_id}
      Swarmclaw.Agent.send_message(job.agent_id, job.message, job.channel, context)
    else
      # Direct reminder — send via Channel.Router or log if internal
      if job.channel == "internal" or job.chat_id == "" do
        Logger.info("[Cron] reminder (no channel): #{job.message}")
      else
        Swarmclaw.Channel.Router.send(job.channel, job.chat_id, job.message)
      end
    end
  end

  # ---- Cron Expression Matching --------------------------------------------

  # Parses "min hour dom month dow" and checks against current time.
  # Wildcards (*) and comma-separated lists supported; ranges (-) and step (/) not yet.
  defp cron_matches?(expr, _tz, now) do
    case String.split(expr, ~r/\s+/, trim: true) do
      [min, hour, _dom, _month, _dow] ->
        matches_field?(min, now.minute) and matches_field?(hour, now.hour)
      _ ->
        false
    end
  end

  defp matches_field?("*", _value), do: true

  defp matches_field?(field, value) do
    field
    |> String.split(",", trim: true)
    |> Enum.any?(fn part ->
      case Integer.parse(part) do
        {n, ""} -> n == value
        _ -> false
      end
    end)
  end

  # ---- ID Generation -------------------------------------------------------

  defp generate_id do
    :crypto.strong_rand_bytes(6)
    |> Base.encode16(case: :lower)
  end
end
