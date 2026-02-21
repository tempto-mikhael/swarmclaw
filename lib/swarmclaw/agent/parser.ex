defmodule Swarmclaw.Agent.Parser do
  @moduledoc """
  Translates Assistant XML outputs into structured Tool Calls.
  Primary format (aligned with zeroclaw-main):
  <tool_call>
  {"name":"shell","arguments":{"command":"ls -la"}}
  </tool_call>

  Legacy fallback format also supported:
  <tool_call>
    <shell>
      <command>ls -la</command>
    </shell>
  </tool_call>
  """

  @doc """
  Splits model output into plain assistant text and parsed tool calls.
  """
  def parse_response(%{"text" => text, "tool_calls" => tool_calls}) do
    cleaned_text = normalize_text(text)
    calls = normalize_native_calls(tool_calls)
    {cleaned_text, calls}
  end

  def parse_response(%{text: text, tool_calls: tool_calls}) do
    cleaned_text = normalize_text(text)
    calls = normalize_native_calls(tool_calls)
    {cleaned_text, calls}
  end

  def parse_response(content) when is_binary(content) do
    {text_parts, calls, remaining} = parse_chunks(content, [], [])

    text_parts =
      [remaining | text_parts]
      |> Enum.reverse()
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    cleaned_text = Enum.join(text_parts, "\n")
    {cleaned_text, calls}
  end

  def parse_response(other), do: {normalize_text(other), []}

  @doc """
  Backward-compatible API returning only parsed tool calls.
  """
  def parse_xml(content) do
    {_text, calls} = parse_response(content)
    calls
  end

  defp parse_chunks(content, text_parts, calls) do
    case String.split(content, "<tool_call>", parts: 2) do
      [head] ->
        {text_parts, Enum.reverse(calls), head}

      [before, rest] ->
        case String.split(rest, "</tool_call>", parts: 2) do
          [malformed] ->
            {text_parts, Enum.reverse(calls), before <> "<tool_call>" <> malformed}

          [inner, after_close] ->
            next_text_parts = [before | text_parts]

            next_calls =
              case extract_call(inner) do
                nil -> calls
                call -> [call | calls]
              end

            parse_chunks(after_close, next_text_parts, next_calls)
        end
    end
  end

  defp extract_call(inner_content) do
    trimmed = String.trim(inner_content)

    case Jason.decode(trimmed) do
      {:ok, %{"name" => tool_name} = parsed} when is_binary(tool_name) and tool_name != "" ->
        payload =
          case Map.get(parsed, "arguments", %{}) do
            args when is_map(args) -> normalize_arguments(args)
            _ -> %{}
          end

        tool_call_id =
          case Map.get(parsed, "tool_call_id") || Map.get(parsed, "id") do
            id when is_binary(id) and id != "" -> id
            _ -> nil
          end

        %{tool: tool_name, payload: payload, tool_call_id: tool_call_id}

      _ ->
        extract_legacy_xml_command(trimmed)
    end
  end

  defp extract_legacy_xml_command(inner_xml) do
    case Regex.run(~r/<([a-zA-Z0-9_]+)>(.*?)<\/\1>/s, inner_xml) do
      nil -> nil
      [_, tool_name, args_xml] ->
        payload = extract_args(args_xml)
        %{tool: tool_name, payload: payload, tool_call_id: nil}
    end
  end

  defp normalize_arguments(args) do
    args
    |> Enum.map(fn
      {k, v} when is_binary(v) -> {k, String.trim(v)}
      {k, v} -> {k, to_string(v)}
    end)
    |> Map.new()
  end

  defp extract_args(args_xml) do
    Regex.scan(~r/<([a-zA-Z0-9_]+)>(.*?)<\/\1>/s, args_xml)
    |> Map.new(fn [_, k, v] -> {k, String.trim(v)} end)
  end

  defp normalize_native_calls(tool_calls) when is_list(tool_calls) do
    tool_calls
    |> Enum.map(&normalize_native_call/1)
    |> Enum.reject(&is_nil/1)
  end

  defp normalize_native_calls(_), do: []

  defp normalize_native_call(%{"name" => name} = call) when is_binary(name) and name != "" do
    arguments =
      case Map.get(call, "arguments", %{}) do
        args when is_map(args) -> normalize_arguments(args)
        _ -> %{}
      end

    tool_call_id =
      case Map.get(call, "tool_call_id") || Map.get(call, "id") do
        id when is_binary(id) and id != "" -> id
        _ -> nil
      end

    %{tool: name, payload: arguments, tool_call_id: tool_call_id}
  end

  defp normalize_native_call(%{name: name} = call) when is_binary(name) and name != "" do
    arguments =
      case Map.get(call, :arguments, %{}) do
        args when is_map(args) -> normalize_arguments(args)
        _ -> %{}
      end

    tool_call_id =
      case Map.get(call, :tool_call_id) || Map.get(call, :id) do
        id when is_binary(id) and id != "" -> id
        _ -> nil
      end

    %{tool: name, payload: arguments, tool_call_id: tool_call_id}
  end

  defp normalize_native_call(_), do: nil

  defp normalize_text(text) when is_binary(text), do: String.trim(text)
  defp normalize_text(nil), do: ""
  defp normalize_text(other), do: other |> to_string() |> String.trim()
end
