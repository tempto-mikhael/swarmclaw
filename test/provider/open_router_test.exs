defmodule Swarmclaw.Provider.OpenRouterTest do
  use ExUnit.Case, async: false

  alias Swarmclaw.Provider.OpenRouter

  setup do
    # Save and restore original config
    original = Application.get_env(:swarmclaw, OpenRouter)

    on_exit(fn ->
      if original do
        Application.put_env(:swarmclaw, OpenRouter, original)
      else
        Application.delete_env(:swarmclaw, OpenRouter)
      end
    end)

    # Ensure no API key in config for missing-key tests
    Application.put_env(:swarmclaw, OpenRouter,
      api_key: nil,
      default_model: "anthropic/claude-sonnet-4",
      site_url: "https://swarmclaw.dev",
      app_name: "swarmclaw_test"
    )

    :ok
  end

  describe "predict/3" do
    test "returns {:error, :missing_api_key} when no key is configured" do
      # Clear env var too (may not be set in test, but be safe)
      original_env = System.get_env("OPENROUTER_API_KEY")

      try do
        System.delete_env("OPENROUTER_API_KEY")

        result = OpenRouter.predict("You are a test bot.", [{:user, "Hello"}])
        assert result == {:error, :missing_api_key}
      after
        if original_env, do: System.put_env("OPENROUTER_API_KEY", original_env)
      end
    end

    test "accepts api_key via options override" do
      # With a dummy key, it will try to call the API and fail with a network error
      # or a 401. Either way, it should not return :missing_api_key.
      result = OpenRouter.predict(
        "You are a test bot.",
        [{:user, "Hello"}],
        api_key: "sk-test-dummy-key-12345",
        retries: 0,
        timeout_ms: 3_000
      )

      # Should NOT be :missing_api_key
      case result do
        {:error, :missing_api_key} ->
          flunk("Should not return :missing_api_key when key is provided via options")
        {:ok, _} ->
          # Unlikely with a dummy key, but acceptable
          :ok
        {:error, _reason} ->
          # Expected: network error, 401, etc.
          :ok
      end
    end
  end

  describe "predict_stream/3" do
    test "returns empty list (not yet implemented)" do
      assert OpenRouter.predict_stream("sys", [{:user, "hi"}]) == []
    end
  end

  describe "behaviour compliance" do
    test "implements Swarmclaw.Provider behaviour" do
      behaviours =
        OpenRouter.__info__(:attributes)
        |> Keyword.get_values(:behaviour)
        |> List.flatten()

      assert Swarmclaw.Provider in behaviours
    end
  end
end
