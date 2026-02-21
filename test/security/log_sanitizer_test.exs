defmodule Swarmclaw.Security.LogSanitizerTest do
  use ExUnit.Case, async: true

  alias Swarmclaw.Security.LogSanitizer

  describe "scrub/1" do
    test "redacts Bearer tokens" do
      msg = ~s(Authorization: Bearer sk-12345abcdef67890xyz)
      scrubbed = LogSanitizer.scrub(msg)
      refute String.contains?(scrubbed, "sk-12345")
      assert String.contains?(scrubbed, "Bearer [REDACTED]")
    end

    test "redacts URL query param: key=" do
      msg = "GET https://api.example.com/v1/data?key=SUPERSECRETKEYVALUE123&format=json"
      scrubbed = LogSanitizer.scrub(msg)
      refute String.contains?(scrubbed, "SUPERSECRETKEYVALUE")
      assert String.contains?(scrubbed, "key=[REDACTED]")
      assert String.contains?(scrubbed, "format=json")
    end

    test "redacts URL query param: token=" do
      msg = "https://oapi.dingtalk.com/robot/send?access_token=abc123secret"
      scrubbed = LogSanitizer.scrub(msg)
      refute String.contains?(scrubbed, "abc123secret")
      assert String.contains?(scrubbed, "access_token=[REDACTED]")
    end

    test "redacts URL query param: password=" do
      msg = "http://api.example.com/login?password=hunter2&user=admin"
      scrubbed = LogSanitizer.scrub(msg)
      refute String.contains?(scrubbed, "hunter2")
      assert String.contains?(scrubbed, "password=[REDACTED]")
      assert String.contains?(scrubbed, "user=admin")
    end

    test "redacts OpenAI-style API keys (sk- prefix)" do
      msg = "Using key: sk-abcdefghijklmnopqrstuvwxyz1234567890"
      scrubbed = LogSanitizer.scrub(msg)
      refute String.contains?(scrubbed, "abcdefghijklmnopqrstuvwxyz")
      assert String.contains?(scrubbed, "[REDACTED]")
    end

    test "redacts Slack bot tokens (xoxb- prefix)" do
      msg = "Token: xoxb-123456789-abcdefgh-ijklmnop"
      scrubbed = LogSanitizer.scrub(msg)
      refute String.contains?(scrubbed, "xoxb-123456789")
      assert String.contains?(scrubbed, "[REDACTED]")
    end

    test "redacts GitHub tokens (ghp_ prefix)" do
      msg = "ghp_ABCDEFghijklmnopqrstuvwxyz1234567890"
      scrubbed = LogSanitizer.scrub(msg)
      refute String.contains?(scrubbed, "ABCDEFghij")
      assert String.contains?(scrubbed, "[REDACTED]")
    end

    test "non-sensitive messages pass through unchanged" do
      msg = "Agent completed task in 1.5s with 3 tool calls"
      assert LogSanitizer.scrub(msg) == msg
    end

    test "handles non-string input gracefully" do
      assert LogSanitizer.scrub(123) == 123
      assert LogSanitizer.scrub(nil) == nil
    end

    test "handles multiple secrets in one message" do
      msg = "key1=sk-aaaaaaaaaaaaaaaaaaaaaa key2=xoxb-bbbbbbbbbbbbbbbbbbbb Bearer ghp_cccccccccccccccccccccccccccccccccccc"
      scrubbed = LogSanitizer.scrub(msg)
      refute String.contains?(scrubbed, "aaaa")
      refute String.contains?(scrubbed, "bbbb")
      refute String.contains?(scrubbed, "cccc")
    end
  end
end
