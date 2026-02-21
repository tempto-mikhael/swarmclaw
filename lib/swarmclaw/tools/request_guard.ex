defmodule Swarmclaw.Tools.RequestGuard do
  @moduledoc """
  Guardrails for outbound HTTP requests.

  Controls:
  - allowed URL schemes
  - optional private-network blocking
  - optional explicit host allowlist
  - request timeout and max response body size
  """

  @app :swarmclaw
  @config_key __MODULE__

  @spec validate(binary()) :: :ok | {:error, binary()}
  def validate(url) when is_binary(url) do
    config = Application.get_env(@app, @config_key, [])
    enabled = Keyword.get(config, :enabled, true)

    if enabled do
      allowed_schemes = Keyword.get(config, :allow_schemes, ["http", "https"])
      allow_private_network = Keyword.get(config, :allow_private_network, false)
      allow_hosts = Keyword.get(config, :allow_hosts, :any)

      with %URI{} = uri <- URI.parse(String.trim(url)),
           true <- is_binary(uri.scheme) and uri.scheme in allowed_schemes,
           host when is_binary(host) and host != "" <- uri.host,
           normalized_host <- String.downcase(host),
           true <- host_allowed?(normalized_host, allow_hosts),
         true <- port_allowed?(uri.scheme, uri.port),
           true <- allow_private_network or not private_host?(normalized_host),
           :ok <- validate_public_dns(normalized_host) do
        :ok
      else
        {:error, reason} -> {:error, reason}
        false -> {:error, "URL blocked by request guard"}
        _ -> {:error, "Invalid URL"}
      end
    else
      :ok
    end
  end

  def validate(_), do: {:error, "Invalid URL"}

  @spec timeout_ms() :: non_neg_integer()
  def timeout_ms do
    Application.get_env(@app, @config_key, [])
    |> Keyword.get(:timeout_ms, 10_000)
  end

  @spec max_body_bytes() :: pos_integer()
  def max_body_bytes do
    Application.get_env(@app, @config_key, [])
    |> Keyword.get(:max_body_bytes, 4_000)
  end

  @spec allow_redirects?() :: boolean()
  def allow_redirects? do
    Application.get_env(@app, @config_key, [])
    |> Keyword.get(:allow_redirects, false)
  end

  @spec max_redirects() :: non_neg_integer()
  def max_redirects do
    Application.get_env(@app, @config_key, [])
    |> Keyword.get(:max_redirects, 3)
  end

  @spec max_response_header_bytes() :: pos_integer()
  def max_response_header_bytes do
    Application.get_env(@app, @config_key, [])
    |> Keyword.get(:max_response_header_bytes, 8_000)
  end

  @spec enforce_public_dns?() :: boolean()
  def enforce_public_dns? do
    Application.get_env(@app, @config_key, [])
    |> Keyword.get(:enforce_public_dns, false)
  end

  @spec user_agent() :: binary()
  def user_agent do
    Application.get_env(@app, @config_key, [])
    |> Keyword.get(:request_user_agent, "swarmclaw/0.1 request-tool")
    |> to_string()
  end

  @spec validate_method(binary() | atom() | nil) :: :ok | {:error, binary()}
  def validate_method(method) do
    config = Application.get_env(@app, @config_key, [])
    enabled = Keyword.get(config, :enabled, true)

    if enabled do
      allowed_methods =
        Keyword.get(config, :allow_methods, ["GET"])
        |> Enum.map(&normalize_method/1)

      normalized = normalize_method(method)

      if normalized != "" and normalized in allowed_methods do
        :ok
      else
        {:error, "HTTP method blocked by request guard"}
      end
    else
      :ok
    end
  end

  @spec validate_content_type(binary() | nil) :: :ok | {:error, binary()}
  def validate_content_type(content_type) when is_binary(content_type) do
    config = Application.get_env(@app, @config_key, [])
    enabled = Keyword.get(config, :enabled, true)

    if enabled do
      allowed =
        Keyword.get(config, :allow_content_types, ["text/plain", "text/html", "application/json"])
        |> Enum.map(&normalize_content_type/1)

      normalized = normalize_content_type(content_type)

      if normalized != "" and normalized in allowed do
        :ok
      else
        {:error, "Response content-type blocked by request guard"}
      end
    else
      :ok
    end
  end

  def validate_content_type(_), do: {:error, "Missing response content-type"}

  @spec validate_effective_url(binary(), binary()) :: :ok | {:error, binary()}
  def validate_effective_url(original_url, effective_url)
      when is_binary(original_url) and is_binary(effective_url) do
    if allow_redirects?() do
      case String.trim(effective_url) do
        "" -> {:error, "Missing effective URL after redirect"}
        url -> validate(url)
      end
    else
      :ok
    end
  end

  def validate_effective_url(_original_url, _effective_url), do: {:error, "Invalid effective URL"}

  @spec validate_headers(list() | map() | nil) :: :ok | {:error, binary()}
  def validate_headers(headers) do
    config = Application.get_env(@app, @config_key, [])
    enabled = Keyword.get(config, :enabled, true)

    if enabled do
      if header_bytes(headers) <= max_response_header_bytes() do
        :ok
      else
        {:error, "Response headers too large"}
      end
    else
      :ok
    end
  end

  defp host_allowed?(_host, :any), do: true

  defp host_allowed?(host, list) when is_list(list) do
    Enum.any?(list, fn allowed ->
      normalized = allowed |> to_string() |> String.trim() |> String.downcase()

      cond do
        normalized == "" -> false
        String.starts_with?(normalized, "*.") -> wildcard_match?(host, normalized)
        true -> host == normalized
      end
    end)
  end

  defp host_allowed?(_host, _), do: false

  defp port_allowed?(scheme, port) do
    allowed_ports =
      Application.get_env(@app, @config_key, [])
      |> Keyword.get(:allow_ports, [80, 443])
      |> Enum.filter(&is_integer/1)

    effective_port =
      case port do
        p when is_integer(p) -> p
        _ -> default_port_for_scheme(scheme)
      end

    is_integer(effective_port) and effective_port in allowed_ports
  end

  defp default_port_for_scheme("http"), do: 80
  defp default_port_for_scheme("https"), do: 443
  defp default_port_for_scheme(_), do: nil

  defp normalize_content_type(value) do
    value
    |> to_string()
    |> String.downcase()
    |> String.split(";", parts: 2)
    |> List.first()
    |> String.trim()
  end

  defp normalize_method(value) do
    value
    |> to_string()
    |> String.trim()
    |> String.upcase()
  end

  defp header_bytes(headers) when is_list(headers) do
    Enum.reduce(headers, 0, fn
      {name, value}, acc -> acc + byte_size(to_string(name)) + byte_size(to_string(value))
      _, acc -> acc
    end)
  end

  defp header_bytes(headers) when is_map(headers) do
    Enum.reduce(headers, 0, fn {name, value}, acc ->
      acc + byte_size(to_string(name)) + byte_size(to_string(value))
    end)
  end

  defp header_bytes(_), do: 0

  defp wildcard_match?(host, wildcard) do
    suffix = String.trim_leading(wildcard, "*.")
    host == suffix or String.ends_with?(host, "." <> suffix)
  end

  defp validate_public_dns(host) do
    if enforce_public_dns?() do
      case parse_ip(host) do
        {:ok, ip} ->
          if public_ip?(ip) do
            :ok
          else
            {:error, "DNS resolved to private or loopback address"}
          end

        :error ->
          case resolve_host(host) do
            {:ok, ips} when ips != [] ->
              if Enum.all?(ips, &public_ip?/1) do
                :ok
              else
                {:error, "DNS resolved to private or loopback address"}
              end

            _ ->
              {:error, "DNS resolution failed"}
          end
      end
    else
      :ok
    end
  end

  defp resolve_host(host) do
    resolver =
      Application.get_env(@app, @config_key, [])
      |> Keyword.get(:resolver_fun)

    if is_function(resolver, 1) do
      resolver.(host)
    else
      char_host = String.to_charlist(host)

      ipv4 =
        case :inet.getaddrs(char_host, :inet) do
          {:ok, addrs} -> addrs
          _ -> []
        end

      ipv6 =
        case :inet.getaddrs(char_host, :inet6) do
          {:ok, addrs} -> addrs
          _ -> []
        end

      all = ipv4 ++ ipv6

      if all == [] do
        {:error, :nxdomain}
      else
        {:ok, all}
      end
    end
  end

  defp parse_ip(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, ip} -> {:ok, ip}
      _ -> :error
    end
  end

  defp public_ip?(ip), do: not private_ip?(ip)

  defp private_ip?({10, _, _, _}), do: true
  defp private_ip?({127, _, _, _}), do: true
  defp private_ip?({192, 168, _, _}), do: true
  defp private_ip?({172, second, _, _}) when second >= 16 and second <= 31, do: true
  defp private_ip?({169, 254, _, _}), do: true
  defp private_ip?({0, 0, 0, 0}), do: true
  defp private_ip?({_, _, _, _}), do: false

  defp private_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp private_ip?({first, _, _, _, _, _, _, _}) when first >= 65152 and first <= 65215, do: true
  defp private_ip?({first, _, _, _, _, _, _, _}) when first >= 64512 and first <= 65023, do: true
  defp private_ip?({_, _, _, _, _, _, _, _}), do: false
  defp private_ip?(_), do: true

  defp private_host?(host) do
    lower = String.downcase(host)

    lower == "localhost" or
      lower == "::1" or
      String.starts_with?(lower, "127.") or
      String.starts_with?(lower, "10.") or
      String.starts_with?(lower, "192.168.") or
      private_172?(lower)
  end

  defp private_172?(host) do
    case String.split(host, ".") do
      ["172", octet | _] ->
        case Integer.parse(octet) do
          {n, ""} -> n >= 16 and n <= 31
          _ -> false
        end

      _ ->
        false
    end
  end
end
