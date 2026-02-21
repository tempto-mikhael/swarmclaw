defmodule Swarmclaw.Provider.OpenAI do
  @moduledoc "Implementation of the OpenAI API via Req."
  @behaviour Swarmclaw.Provider
  alias Swarmclaw.SecretString
  require Logger

  @impl true
  def predict(system_prompt, history, options \\ []) do
    raw_key = Keyword.get(options, :api_key) || System.get_env("OPENAI_API_KEY")
    api_key = if raw_key, do: SecretString.wrap(raw_key), else: nil
    model = Keyword.get(options, :model, "gpt-4-turbo-preview")
    provider_cfg = Application.get_env(:swarmclaw, Swarmclaw.Provider, [])
    timeout_ms = Keyword.get(options, :timeout_ms, Keyword.get(provider_cfg, :timeout_ms, 20_000))
    retries = Keyword.get(options, :retries, Keyword.get(provider_cfg, :retries, 2))
    retry_backoff_ms =
      Keyword.get(options, :retry_backoff_ms, Keyword.get(provider_cfg, :retry_backoff_ms, 300))

    if SecretString.empty?(api_key) do
      Logger.error("Provider.OpenAI requires an API key.")
      {:error, :missing_api_key}
    else
      messages = build_messages(system_prompt, history)
      payload = %{model: model, messages: messages}

      # Emitting telemetry 
      :telemetry.span(
        [:swarmclaw, :provider],
        %{provider: "openai"},
        fn ->
          request_fun = fn ->
            Req.post("https://api.openai.com/v1/chat/completions",
              json: payload,
              auth: {:bearer, SecretString.expose(api_key)},
              receive_timeout: timeout_ms,
              retry: false
            )
          end

          case do_request_with_retry(request_fun, retries, retry_backoff_ms) do
            {:ok, %{status: 200, body: %{"choices" => [%{"message" => message} | _]}}} ->
              {{:ok, normalize_response(message)}, %{response: :success}}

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

  defp build_messages(sys, hist) do
    system_msg = [%{role: "system", content: sys}]
    
    historical = Enum.map(hist, fn
      {:user, content} -> %{role: "user", content: content}
      {:assistant, content} -> %{role: "assistant", content: content}
      {:system, content} -> %{role: "system", content: content}
    end)

    system_msg ++ historical
  end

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

  defp normalize_tool_call(%{"function" => %{"name" => name} = function_call} = call)
       when is_binary(name) and name != "" do
    arguments = decode_arguments(Map.get(function_call, "arguments"))

    %{
      "name" => name,
      "id" => Map.get(call, "id"),
      "arguments" => arguments
    }
  end

  defp normalize_tool_call(%{"name" => name} = call) when is_binary(name) and name != "" do
    %{
      "name" => name,
      "id" => Map.get(call, "id"),
      "arguments" => normalize_arguments_map(Map.get(call, "arguments", %{}))
    }
  end

  defp normalize_tool_call(_), do: nil

  defp decode_arguments(arguments) when is_binary(arguments) do
    case Jason.decode(arguments) do
      {:ok, args} when is_map(args) -> normalize_arguments_map(args)
      _ -> %{}
    end
  end

  defp decode_arguments(arguments) when is_map(arguments), do: normalize_arguments_map(arguments)
  defp decode_arguments(_), do: %{}

  defp normalize_arguments_map(map) do
    Map.new(map, fn
      {k, v} when is_binary(v) -> {k, String.trim(v)}
      {k, v} -> {k, to_string(v)}
    end)
  end

  defp normalize_text(text) when is_binary(text), do: String.trim(text)
  defp normalize_text(nil), do: ""
  defp normalize_text(other), do: other |> to_string() |> String.trim()

  defp do_request_with_retry(request_fun, retries, backoff) do
    case request_fun.() do
      {:ok, %{status: status}} when status in 500..599 and retries > 0 ->
        Process.sleep(backoff)
        do_request_with_retry(request_fun, retries - 1, backoff)

      {:error, _reason} when retries > 0 ->
        Process.sleep(backoff)
        do_request_with_retry(request_fun, retries - 1, backoff)

      {:ok, _} = ok ->
        ok

      error ->
        error
    end
  end
end
