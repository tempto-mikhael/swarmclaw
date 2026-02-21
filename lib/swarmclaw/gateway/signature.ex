defmodule Swarmclaw.Gateway.Signature do
  @moduledoc """
  Optional webhook signature verification with replay-window protection.

  Expected headers:
  - `x-zc-signature`: hex-encoded HMAC-SHA256
  - `x-zc-timestamp`: unix epoch seconds
  """

  @app :swarmclaw
  @config_key __MODULE__

  @spec verify(Plug.Conn.t(), binary()) :: :ok | {:error, :unauthorized}
  def verify(conn, body) do
    config = Application.get_env(@app, @config_key, [])

    if Keyword.get(config, :enabled, false) do
      secret = Keyword.get(config, :secret, "")
      max_skew = Keyword.get(config, :max_skew_seconds, 300)

      with true <- is_binary(secret) and secret != "",
           timestamp when is_binary(timestamp) <- header(conn, "x-zc-timestamp"),
           signature when is_binary(signature) <- header(conn, "x-zc-signature"),
           {:ok, ts_int} <- parse_timestamp(timestamp),
           true <- fresh_timestamp?(ts_int, max_skew),
           expected <- expected_signature(secret, timestamp, body),
           true <- secure_compare(signature, expected) do
        :ok
      else
        _ -> {:error, :unauthorized}
      end
    else
      :ok
    end
  end

  defp header(conn, name) do
    conn
    |> Plug.Conn.get_req_header(name)
    |> List.first()
  end

  defp parse_timestamp(raw) do
    case Integer.parse(raw) do
      {value, ""} -> {:ok, value}
      _ -> {:error, :invalid_timestamp}
    end
  end

  defp fresh_timestamp?(timestamp, max_skew) do
    now = DateTime.utc_now() |> DateTime.to_unix()
    abs(now - timestamp) <= max_skew
  end

  defp expected_signature(secret, timestamp, body) do
    :crypto.mac(:hmac, :sha256, secret, timestamp <> "." <> body)
    |> Base.encode16(case: :lower)
  end

  defp secure_compare(a, b) when is_binary(a) and is_binary(b) do
    if byte_size(a) == byte_size(b) do
      Plug.Crypto.secure_compare(a, b)
    else
      false
    end
  end
end
