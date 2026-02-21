defmodule Swarmclaw.Autonomy.CronTest do
  use ExUnit.Case, async: false

  alias Swarmclaw.Autonomy.Cron

  describe "add_job/1 — schedule variants" do
    test "accepts every_seconds schedule" do
      assert {:ok, id} = Cron.add_job(%{"message" => "tick", "every_seconds" => 3600})
      assert is_binary(id) and byte_size(id) > 0
      Cron.remove_job(id)
    end

    test "accepts one-time 'at' ISO datetime" do
      future = DateTime.utc_now() |> DateTime.add(7200, :second) |> DateTime.to_iso8601()
      assert {:ok, id} = Cron.add_job(%{"message" => "once", "at" => future})
      Cron.remove_job(id)
    end

    test "accepts cron_expr schedule" do
      assert {:ok, id} = Cron.add_job(%{"message" => "daily", "cron_expr" => "0 9 * * *", "tz" => "UTC"})
      Cron.remove_job(id)
    end

    test "returns error when no schedule given" do
      assert {:error, msg} = Cron.add_job(%{"message" => "nothing"})
      assert msg =~ "every_seconds" or msg =~ "Provide"
    end

    test "returns error for malformed 'at' datetime" do
      assert {:error, _} = Cron.add_job(%{"message" => "bad", "at" => "not-a-date"})
    end
  end

  describe "list_jobs/0" do
    test "returns empty list when no jobs" do
      # Remove everything first
      Enum.each(Cron.list_jobs(), fn j -> Cron.remove_job(j.id) end)
      assert [] = Cron.list_jobs()
    end

    test "lists added jobs" do
      {:ok, id} = Cron.add_job(%{"message" => "listed", "every_seconds" => 600})
      jobs = Cron.list_jobs()
      assert Enum.any?(jobs, fn j -> j.id == id end)
      Cron.remove_job(id)
    end

    test "includes schedule description" do
      {:ok, id} = Cron.add_job(%{"message" => "sched-test", "every_seconds" => 120})
      [job | _] = Enum.filter(Cron.list_jobs(), fn j -> j.id == id end)
      assert job.schedule =~ "120s"
      Cron.remove_job(id)
    end
  end

  describe "remove_job/1" do
    test "removes an existing job" do
      {:ok, id} = Cron.add_job(%{"message" => "to-remove", "every_seconds" => 9999})
      assert :ok = Cron.remove_job(id)
      refute Enum.any?(Cron.list_jobs(), fn j -> j.id == id end)
    end

    test "returns error for non-existent job" do
      assert {:error, :not_found} = Cron.remove_job("no-such-job-xyz")
    end
  end

  describe "one-time job auto-removes on fire" do
    test "at job fires and disappears" do
      # Set the job to fire ~10ms from now
      soon = DateTime.utc_now() |> DateTime.add(10, :millisecond) |> DateTime.to_iso8601()
      {:ok, id} = Cron.add_job(%{"message" => "instant", "at" => soon})

      # Wait long enough for it to fire
      Process.sleep(200)

      refute Enum.any?(Cron.list_jobs(), fn j -> j.id == id end)
    end
  end
end
