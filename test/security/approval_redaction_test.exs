defmodule Swarmclaw.Tools.ApprovalRedactionTest do
  use ExUnit.Case, async: true

  alias Swarmclaw.Tools.Approval

  describe "redact_sensitive_keys/1" do
    test "redacts known sensitive keys" do
      input = %{
        "api_key" => "sk-secret123",
        "password" => "hunter2",
        "token" => "xoxb-slack-token",
        "name" => "safe-value"
      }

      result = Approval.redact_sensitive_keys(input)

      assert result["api_key"] == "[REDACTED]"
      assert result["password"] == "[REDACTED]"
      assert result["token"] == "[REDACTED]"
      assert result["name"] == "safe-value"
    end

    test "redacts nested maps recursively" do
      input = %{
        "config" => %{
          "credentials" => %{
            "secret" => "top-secret-value"
          },
          "host" => "example.com"
        }
      }

      result = Approval.redact_sensitive_keys(input)

      assert result["config"]["credentials"] == "[REDACTED]"
      assert result["config"]["host"] == "example.com"
    end

    test "redacts values that look like API keys" do
      input = %{
        "header" => "Bearer sk-abcdefghijkl1234567890",
        "note" => "just a regular note"
      }

      result = Approval.redact_sensitive_keys(input)

      # The value contains "Bearer " which triggers looks_like_secret?
      refute String.contains?(result["header"], "sk-abcdefghijkl")
      assert result["note"] == "just a regular note"
    end

    test "redacts values with URL-embedded credentials" do
      input = %{
        "url" => "https://api.example.com/data?key=SECRETKEYVALUE&format=json"
      }

      result = Approval.redact_sensitive_keys(input)

      refute String.contains?(result["url"], "SECRETKEYVALUE")
      assert String.contains?(result["url"], "key=[REDACTED]")
    end

    test "passes through non-map input unchanged" do
      assert Approval.redact_sensitive_keys("hello") == "hello"
      assert Approval.redact_sensitive_keys(42) == 42
      assert Approval.redact_sensitive_keys(nil) == nil
    end

    test "handles atom keys matching sensitive names" do
      input = %{api_key: "sk-12345", safe: "ok"}

      result = Approval.redact_sensitive_keys(input)

      assert result[:api_key] == "[REDACTED]"
      assert result[:safe] == "ok"
    end

    test "handles access_token and bot_token" do
      input = %{
        "access_token" => "EAAB1234567890",
        "bot_token" => "bot123:ABCdefGHI"
      }

      result = Approval.redact_sensitive_keys(input)

      assert result["access_token"] == "[REDACTED]"
      assert result["bot_token"] == "[REDACTED]"
    end
  end

  describe "looks_like_secret?/1" do
    test "detects Bearer tokens" do
      assert Approval.looks_like_secret?("Bearer sk-abc123")
    end

    test "detects sk- prefixed keys" do
      assert Approval.looks_like_secret?("sk-proj-abcdef1234567890")
    end

    test "detects Slack bot tokens" do
      assert Approval.looks_like_secret?("xoxb-123456789-abcdefgh")
    end

    test "detects GitHub PATs" do
      assert Approval.looks_like_secret?("ghp_ABCDEFghijklmnopqrst1234567890x")
    end

    test "detects GitLab PATs" do
      assert Approval.looks_like_secret?("glpat-aBcDeFgHiJkLmNoP")
    end

    test "detects Telegram bot tokens" do
      assert Approval.looks_like_secret?("bot123456:ABCdefGHIjklMNO")
    end

    test "detects URLs with credential params" do
      assert Approval.looks_like_secret?("https://api.example.com?key=abc123")
      assert Approval.looks_like_secret?("https://api.example.com?token=abc123")
    end

    test "rejects normal text" do
      refute Approval.looks_like_secret?("hello world")
      refute Approval.looks_like_secret?("just a regular string")
      refute Approval.looks_like_secret?("12345")
    end
  end

  describe "redact_credential_in_value/1" do
    test "redacts URL query param key=" do
      val = "https://api.example.com/v1?key=SECRET123&format=json"
      result = Approval.redact_credential_in_value(val)

      refute String.contains?(result, "SECRET123")
      assert String.contains?(result, "key=[REDACTED]")
      assert String.contains?(result, "format=json")
    end

    test "redacts Bearer token in string" do
      val = "Authorization: Bearer sk-somesecretkey1234"
      result = Approval.redact_credential_in_value(val)

      refute String.contains?(result, "sk-somesecretkey1234")
      assert String.contains?(result, "Bearer [REDACTED]")
    end

    test "redacts multiple credential params" do
      val = "https://api.example.com?access_token=SECRET1&secret=SECRET2"
      result = Approval.redact_credential_in_value(val)

      refute String.contains?(result, "SECRET1")
      refute String.contains?(result, "SECRET2")
    end
  end
end
