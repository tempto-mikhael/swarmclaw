defmodule Swarmclaw.SecretStringTest do
  use ExUnit.Case, async: true

  alias Swarmclaw.SecretString

  describe "wrap/1" do
    test "wraps a plain string" do
      secret = SecretString.wrap("sk-12345678901234567890")
      assert %SecretString{} = secret
    end

    test "is idempotent (wrapping a SecretString returns itself)" do
      s1 = SecretString.wrap("hello")
      s2 = SecretString.wrap(s1)
      assert s1 === s2
    end

    test "wraps nil" do
      secret = SecretString.wrap(nil)
      assert %SecretString{} = secret
    end
  end

  describe "expose/1" do
    test "returns the raw string value" do
      secret = SecretString.wrap("my-api-key")
      assert SecretString.expose(secret) == "my-api-key"
    end

    test "passes through plain strings" do
      assert SecretString.expose("plain") == "plain"
    end

    test "passes through nil" do
      assert SecretString.expose(nil) == nil
    end

    test "exposes nil for nil-wrapped secret" do
      secret = SecretString.wrap(nil)
      assert SecretString.expose(secret) == nil
    end
  end

  describe "empty?/1" do
    test "nil-wrapped is empty" do
      assert SecretString.empty?(SecretString.wrap(nil))
    end

    test "empty-string-wrapped is empty" do
      assert SecretString.empty?(SecretString.wrap(""))
    end

    test "non-empty wrapped is not empty" do
      refute SecretString.empty?(SecretString.wrap("sk-123"))
    end

    test "plain nil is empty" do
      assert SecretString.empty?(nil)
    end

    test "plain empty string is empty" do
      assert SecretString.empty?("")
    end

    test "plain non-empty string is not empty" do
      refute SecretString.empty?("hello")
    end
  end

  describe "Inspect protocol (redaction)" do
    test "inspect never shows the raw value" do
      secret = SecretString.wrap("sk-SUPERSECRETKEY123456789")
      output = inspect(secret)
      refute String.contains?(output, "SUPERSECRETKEY")
      assert output == "\"[REDACTED]\""
    end

    test "inspect works the same for any secret" do
      s1 = SecretString.wrap("short")
      s2 = SecretString.wrap("a-very-long-key-that-should-never-appear-in-logs")
      assert inspect(s1) == inspect(s2)
      assert inspect(s1) == "\"[REDACTED]\""
    end
  end

  describe "String.Chars protocol (redaction)" do
    test "to_string never shows the raw value" do
      secret = SecretString.wrap("ghp_SuperSecretGitHubToken12345")
      output = to_string(secret)
      refute String.contains?(output, "SuperSecret")
      assert output == "[REDACTED]"
    end

    test "string interpolation is redacted" do
      secret = SecretString.wrap("xoxb-slack-bot-token-secret")
      msg = "Token: #{secret}"
      refute String.contains?(msg, "xoxb-")
      assert msg == "Token: [REDACTED]"
    end
  end

  describe "masked/1" do
    test "shows first 4 chars only for longer secrets" do
      secret = SecretString.wrap("sk-12345678901234567890")
      assert SecretString.masked(secret) == "sk-1..."
    end

    test "fully redacts short secrets" do
      secret = SecretString.wrap("abc")
      assert SecretString.masked(secret) == "[REDACTED]"
    end

    test "handles nil" do
      secret = SecretString.wrap(nil)
      assert SecretString.masked(secret) == "[nil]"
    end
  end

  describe "defense against accidental exposure in data structures" do
    test "map with SecretString inspects safely" do
      state = %{
        channel: "telegram",
        bot_token: SecretString.wrap("123456:ABC-DEF1234ghIkl-zyx57W2v1u123ew11"),
        default_agent: "default"
      }
      output = inspect(state)
      refute String.contains?(output, "ABC-DEF")
      refute String.contains?(output, "123456:")
      assert String.contains?(output, "[REDACTED]")
    end

    test "list of secrets inspects safely" do
      secrets = [
        SecretString.wrap("sk-key1111111111111111"),
        SecretString.wrap("sk-key2222222222222222")
      ]
      output = inspect(secrets)
      refute String.contains?(output, "key1111")
      refute String.contains?(output, "key2222")
    end

    test "nested structure remains safe under inspect" do
      nested = %{
        provider: %{
          name: "openai",
          credentials: %{
            api_key: SecretString.wrap("sk-proj-ABCDEFGHIJ1234567890"),
            org_id: "org-public-visible"
          }
        }
      }
      output = inspect(nested)
      refute String.contains?(output, "ABCDEFGHIJ")
      assert String.contains?(output, "org-public-visible")
    end
  end
end
