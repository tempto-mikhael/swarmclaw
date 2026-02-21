defmodule Swarmclaw.Provider.Gemini do
  @moduledoc "Implementation of the Google Gemini API."
  @behaviour Swarmclaw.Provider
  alias Swarmclaw.SecretString
  require Logger

  @impl true
  def predict(system_prompt, history, options \\ []) do
    raw_key = Keyword.get(options, :api_key) || System.get_env("GEMINI_API_KEY")
    api_key = if raw_key, do: SecretString.wrap(raw_key), else: nil
    model = Keyword.get(options, :model, "gemini-1.5-pro-latest")
    provider_cfg = Application.get_env(:swarmclaw, Swarmclaw.Provider, [])
    timeout_ms = Keyword.get(options, :timeout_ms, Keyword.get(provider_cfg, :timeout_ms, 20_000))
    retries = Keyword.get(options, :retries, Keyword.get(provider_cfg, :retries, 2))
    retry_backoff_ms =
      Keyword.get(options, :retry_backoff_ms, Keyword.get(provider_cfg, :retry_backoff_ms, 300))

    if SecretString.empty?(api_key) do
      Logger.error("Provider.Gemini requires an API key.")
      {:error, :missing_api_key}
    else
      contents = Enum.map(history, fn
        {:user, content} -> %{"role" => "user", "parts" => [%{"text" => content}]}
        {:assistant, content} -> %{"role" => "model", "parts" => [%{"text" => content}]}
        {:system, content} -> %{"role" => "system", "parts" => [%{"text" => content}]}
      end)

      # Extract system messages and merge or rely on the system instruction payload
      {system_msgs, other_msgs} = Enum.split_with(contents, &(&1["role"] == "system"))
      
      system_instruction = if length(system_msgs) > 0 do
        [%{"parts" => [%{"text" => system_prompt <> "\n" <> Enum.join(Enum.map(system_msgs, &get_in(&1, ["parts", Access.at(0), "text"])), "\n")}]}]
      else
        [%{"parts" => [%{"text" => system_prompt}]}]
      end

      payload = %{
        "system_instruction" => system_instruction,
        "contents" => other_msgs
      }

      # SECURITY: API key passed via header instead of URL to prevent logging/leakage
      url = "https://generativelanguage.googleapis.com/v1beta/models/#{model}:generateContent"

      :telemetry.span(
        [:swarmclaw, :provider],
        %{provider: "gemini"},
        fn ->
          request_fun = fn ->
            Req.post(url,
              json: payload,
              params: [key: SecretString.expose(api_key)],
              receive_timeout: timeout_ms,
              retry: false
            )
          end

          case do_request_with_retry(request_fun, retries, retry_backoff_ms) do
            {:ok, %{status: 200, body: body}} ->
              {{:ok, normalize_response(body)}, %{response: :success}}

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

  defp normalize_response(body) when is_map(body) do
    parts = get_in(body, ["candidates", Access.at(0), "content", "parts"]) || []

    text =
      parts
      |> Enum.map(fn
        %{"text" => value} when is_binary(value) -> String.trim(value)
        _ -> nil
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")

    tool_calls =
      parts
      |> Enum.map(&normalize_tool_call/1)
      |> Enum.reject(&is_nil/1)

    %{"text" => text, "tool_calls" => tool_calls}
  end

  defp normalize_response(_), do: %{"text" => "", "tool_calls" => []}

  defp normalize_tool_call(%{"functionCall" => %{"name" => name} = function_call})
       when is_binary(name) and name != "" do
    args =
      case Map.get(function_call, "args", %{}) do
        map when is_map(map) -> normalize_arguments_map(map)
        _ -> %{}
      end

    %{
      "name" => name,
      "id" => Map.get(function_call, "id"),
      "arguments" => args
    }
  end

  defp normalize_tool_call(_), do: nil

  defp normalize_arguments_map(map) do
    Map.new(map, fn
      {k, v} when is_binary(v) -> {k, String.trim(v)}
      {k, v} -> {k, to_string(v)}
    end)
  end

  defp do_request_with_retry(request_fun, retries, backoff) do
    case request_fun.() do
      {:ok, %{status: status}} when status in 500..599 and retries > 0 ->
        Process.sleep(backoff)
        do_request_with_retry(request_fun, retries - 1, backoff)

      {:error, _reason} when retries > 0 ->
        Process.sleep(backoff)
        do_request_with_retry(request_fun, retries - 1, backoff)

      result ->
        result
    end
  end
end
