defmodule Swarmclaw.Provider.Anthropic do
  @moduledoc "Implementation of the Anthropic Claude API via Req."
  @behaviour Swarmclaw.Provider
  alias Swarmclaw.SecretString
  require Logger

  @impl true
  def predict(system_prompt, history, options \\ []) do
    raw_key = Keyword.get(options, :api_key) || System.get_env("ANTHROPIC_API_KEY")
    api_key = if raw_key, do: SecretString.wrap(raw_key), else: nil
    model = Keyword.get(options, :model, "claude-3-opus-20240229")
    provider_cfg = Application.get_env(:swarmclaw, Swarmclaw.Provider, [])
    timeout_ms = Keyword.get(options, :timeout_ms, Keyword.get(provider_cfg, :timeout_ms, 20_000))
    retries = Keyword.get(options, :retries, Keyword.get(provider_cfg, :retries, 2))
    retry_backoff_ms =
      Keyword.get(options, :retry_backoff_ms, Keyword.get(provider_cfg, :retry_backoff_ms, 300))

    if SecretString.empty?(api_key) do
      Logger.error("Provider.Anthropic requires an API key.")
      {:error, :missing_api_key}
    else
      messages = Enum.map(history, fn
        {:user, content} -> %{role: "user", content: content}
        {:assistant, content} -> %{role: "assistant", content: content}
        {:system, content} -> %{role: "user", content: content}
      end)
      
      payload = %{
        model: model,
        max_tokens: 4096,
        system: system_prompt,
        messages: messages
      }

      :telemetry.span(
        [:swarmclaw, :provider],
        %{provider: "anthropic"},
        fn ->
          headers = [
            {"x-api-key", SecretString.expose(api_key)},
            {"anthropic-version", "2023-06-01"},
            {"content-type", "application/json"}
          ]

          request_fun = fn ->
            Req.post("https://api.anthropic.com/v1/messages",
              json: payload,
              headers: headers,
              receive_timeout: timeout_ms,
              retry: false
            )
          end

          case do_request_with_retry(request_fun, retries, retry_backoff_ms) do
            {:ok, %{status: 200, body: %{"content" => content_blocks}}} ->
              {{:ok, normalize_response(content_blocks)}, %{response: :success}}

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

  defp normalize_response(content_blocks) when is_list(content_blocks) do
    text =
      content_blocks
      |> Enum.filter(&(Map.get(&1, "type") == "text" and is_binary(Map.get(&1, "text"))))
      |> Enum.map(&String.trim(Map.get(&1, "text")))
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")

    tool_calls =
      content_blocks
      |> Enum.map(&normalize_tool_call/1)
      |> Enum.reject(&is_nil/1)

    %{"text" => text, "tool_calls" => tool_calls}
  end

  defp normalize_response(_), do: %{"text" => "", "tool_calls" => []}

  defp normalize_tool_call(%{"type" => "tool_use", "name" => name} = block)
       when is_binary(name) and name != "" do
    input =
      case Map.get(block, "input", %{}) do
        args when is_map(args) -> normalize_arguments_map(args)
        _ -> %{}
      end

    %{
      "name" => name,
      "id" => Map.get(block, "id"),
      "arguments" => input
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
