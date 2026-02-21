defmodule Swarmclaw.Provider.OpenRouter do
  @moduledoc """
  Universal LLM provider via OpenRouter (openrouter.ai).

  OpenRouter provides a single OpenAI-compatible API gateway to 100+ models
  from every major provider (OpenAI, Anthropic, Google, Meta, Mistral, DeepSeek,
  Groq, Cohere, etc.) using a single API key.

  This replaces nanobot's LiteLLM integration with a zero-dependency Elixir equivalent.

  Configuration:
      config :swarmclaw, Swarmclaw.Provider.OpenRouter,
        api_key: System.get_env("OPENROUTER_API_KEY"),
        default_model: "anthropic/claude-sonnet-4",
        site_url: "https://swarmclaw.dev",
        app_name: "swarmclaw"

  Model examples:
  - "openai/gpt-4o"
  - "anthropic/claude-sonnet-4"
  - "google/gemini-2.0-flash"
  - "meta-llama/llama-3.1-405b-instruct"
  - "deepseek/deepseek-chat"
  - "mistralai/mistral-large-latest"
  """
  @behaviour Swarmclaw.Provider
  alias Swarmclaw.SecretString
  require Logger

  @api_url "https://openrouter.ai/api/v1/chat/completions"
  @config_key __MODULE__
  @app :swarmclaw

  @impl true
  def predict(system_prompt, history, options \\ []) do
    config = Application.get_env(@app, @config_key, [])

    raw_key = Keyword.get(options, :api_key) ||
              Keyword.get(config, :api_key) ||
              System.get_env("OPENROUTER_API_KEY")

    api_key = if raw_key, do: SecretString.wrap(raw_key), else: nil

    model = Keyword.get(options, :model) ||
            Keyword.get(config, :default_model, "anthropic/claude-sonnet-4")

    site_url  = Keyword.get(config, :site_url, "https://swarmclaw.dev")
    app_name  = Keyword.get(config, :app_name, "swarmclaw")
    provider_cfg = Application.get_env(@app, Swarmclaw.Provider, [])
    timeout_ms = Keyword.get(options, :timeout_ms, Keyword.get(provider_cfg, :timeout_ms, 60_000))
    retries    = Keyword.get(options, :retries, Keyword.get(provider_cfg, :retries, 3))
    retry_backoff_ms = Keyword.get(options, :retry_backoff_ms,
                         Keyword.get(provider_cfg, :retry_backoff_ms, 300))
    max_tokens = Keyword.get(options, :max_tokens, 4096)
    temperature = Keyword.get(options, :temperature)

    tools = Keyword.get(options, :tools, [])

    if SecretString.empty?(api_key) do
      Logger.error("Provider.OpenRouter requires an API key.")
      {:error, :missing_api_key}
    else
      messages = build_messages(system_prompt, history)

      payload =
        %{model: model, messages: messages, max_tokens: max_tokens}
        |> maybe_put(:temperature, temperature)
        |> maybe_put_tools(tools)

      headers = [
        {"authorization", "Bearer #{SecretString.expose(api_key)}"},
        {"content-type", "application/json"},
        {"http-referer", site_url},
        {"x-title", app_name}
      ]

      :telemetry.span(
        [:swarmclaw, :provider],
        %{provider: "openrouter", model: model},
        fn ->
          request_fun = fn ->
            Req.post(@api_url,
              json: payload,
              headers: headers,
              receive_timeout: timeout_ms,
              retry: false
            )
          end

          case do_request_with_retry(request_fun, retries, retry_backoff_ms) do
            {:ok, %{status: 200, body: %{"choices" => [%{"message" => message} | _]}}} ->
              {{:ok, normalize_response(message)}, %{response: :success, model: model}}

            {:ok, %{status: status, body: body}} ->
              {{:error, body}, %{response: :error, status: status}}

            {:error, reason} ->
              {{:error, reason}, %{response: :error}}
          end
        end
      )
    end
  end

  @impl true
  def predict_stream(_sys, _hist, _opts \\ []), do: []

  # ---- Message Building ----------------------------------------------------

  defp build_messages(sys, hist) do
    system_msg = [%{role: "system", content: sys}]

    historical = Enum.map(hist, fn
      {:user, content} -> %{role: "user", content: content}
      {:assistant, content} -> %{role: "assistant", content: content}
      {:system, content} -> %{role: "system", content: content}
    end)

    system_msg ++ historical
  end

  # ---- Response Normalization (OpenAI-compatible) --------------------------

  defp normalize_response(message) when is_map(message) do
    %{
      "text" => normalize_text(Map.get(message, "content")),
      "tool_calls" => normalize_tool_calls(Map.get(message, "tool_calls", []))
    }
  end

  defp normalize_tool_calls(calls) when is_list(calls) do
    calls
    |> Enum.map(&normalize_tool_call/1)
    |> Enum.reject(&is_nil/1)
  end

  defp normalize_tool_calls(_), do: []

  defp normalize_tool_call(%{"function" => %{"name" => name} = func} = call)
       when is_binary(name) and name != "" do
    arguments = decode_arguments(Map.get(func, "arguments"))

    %{
      "name" => name,
      "id" => Map.get(call, "id"),
      "arguments" => arguments
    }
  end

  defp normalize_tool_call(%{"name" => name} = call)
       when is_binary(name) and name != "" do
    %{
      "name" => name,
      "id" => Map.get(call, "id"),
      "arguments" => normalize_arguments_map(Map.get(call, "arguments", %{}))
    }
  end

  defp normalize_tool_call(_), do: nil

  defp decode_arguments(nil), do: %{}

  defp decode_arguments(args) when is_binary(args) do
    case Jason.decode(args) do
      {:ok, map} when is_map(map) -> normalize_arguments_map(map)
      _ -> %{}
    end
  end

  defp decode_arguments(args) when is_map(args), do: normalize_arguments_map(args)
  defp decode_arguments(_), do: %{}

  defp normalize_arguments_map(args) when is_map(args) do
    Map.new(args, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {to_string(k), v}
    end)
  end

  defp normalize_arguments_map(_), do: %{}

  defp normalize_text(nil), do: ""
  defp normalize_text(text) when is_binary(text), do: String.trim(text)
  defp normalize_text(_), do: ""

  # ---- Retry Logic ---------------------------------------------------------

  defp do_request_with_retry(fun, 0, _backoff), do: safe_request(fun)

  defp do_request_with_retry(fun, retries, backoff) do
    case safe_request(fun) do
      {:ok, %{status: status}} = ok when status < 400 -> ok
      {:ok, %{status: 429}} = _rate_limited ->
        Logger.warning("OpenRouter 429 rate-limited, retrying in #{backoff}ms...")
        Process.sleep(backoff)
        do_request_with_retry(fun, retries - 1, backoff * 2)
      {:ok, %{status: status}} = ok when status < 500 -> ok
      {:ok, _} = _retriable ->
        Process.sleep(backoff)
        do_request_with_retry(fun, retries - 1, backoff * 2)
      {:error, _} = err ->
        if retries > 0 do
          Process.sleep(backoff)
          do_request_with_retry(fun, retries - 1, backoff * 2)
        else
          err
        end
    end
  end

  defp safe_request(fun) do
    try do
      fun.()
    rescue
      e -> {:error, Exception.message(e)}
    end
  end

  # ---- Payload Helpers -----------------------------------------------------

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_tools(map, []), do: map
  defp maybe_put_tools(map, tools), do: Map.put(map, :tools, tools)
end
