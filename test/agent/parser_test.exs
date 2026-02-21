defmodule Swarmclaw.Agent.ParserTest do
  use ExUnit.Case, async: true

  alias Swarmclaw.Agent.Parser

  test "parses JSON tool calls wrapped in <tool_call> tags" do
    content = """
    Thinking...
    <tool_call>{\"name\":\"shell\",\"arguments\":{\"command\":\"echo hi\"}}</tool_call>
    Done.
    """

    assert [%{tool: "shell", payload: %{"command" => "echo hi"}, tool_call_id: nil}] = Parser.parse_xml(content)
  end

  test "parse_response extracts clean assistant text and tool calls" do
    content = """
    Checking now.
    <tool_call>{\"name\":\"request\",\"arguments\":{\"url\":\"https://example.com\"}}</tool_call>
    Finished plan.
    """

    {text, calls} = Parser.parse_response(content)

    assert text == "Checking now.\nFinished plan."
    assert [%{tool: "request", payload: %{"url" => "https://example.com"}, tool_call_id: nil}] = calls
  end

  test "parses legacy XML tool call format" do
    content = """
    <tool_call>
      <shell>
        <command>echo legacy</command>
      </shell>
    </tool_call>
    """

    assert [%{tool: "shell", payload: %{"command" => "echo legacy"}, tool_call_id: nil}] = Parser.parse_xml(content)
  end

  test "captures tool_call_id when present in JSON envelope" do
    content =
      "<tool_call>{\"name\":\"shell\",\"tool_call_id\":\"tc_123\",\"arguments\":{\"command\":\"echo hi\"}}</tool_call>"

    assert [%{tool: "shell", payload: %{"command" => "echo hi"}, tool_call_id: "tc_123"}] = Parser.parse_xml(content)
  end

  test "ignores malformed tool calls" do
    content = "<tool_call>{not json}</tool_call>"

    assert [] = Parser.parse_xml(content)
  end

  test "parses native structured response maps" do
    response = %{
      text: "Native response",
      tool_calls: [
        %{name: "request", id: "native_1", arguments: %{"url" => "https://example.com"}}
      ]
    }

    {text, calls} = Parser.parse_response(response)

    assert text == "Native response"
    assert [%{tool: "request", payload: %{"url" => "https://example.com"}, tool_call_id: "native_1"}] = calls
  end
end
