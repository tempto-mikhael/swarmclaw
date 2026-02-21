defmodule Swarmclaw.Channel.Email do
  @moduledoc """
  Email channel: IMAP polling for inbound, SMTP for outbound.

  Polls an IMAP mailbox at regular intervals, forwarding new unread messages to
  the configured agent. Replies are sent via SMTP.

  ## Config
    config :swarmclaw, :channels,
      email: [
        enabled: true,
        imap_host: "imap.gmail.com",
        imap_port: 993,
        imap_ssl: true,
        smtp_host: "smtp.gmail.com",
        smtp_port: 587,
        smtp_ssl: false,           # true for 465, false for 587 STARTTLS
        username: "bot@example.com",
        password: "app-password",
        from_name: "Swarmclaw Bot",
        default_agent: "default",
        allow_from: [],            # [] = all sender addresses allowed
        poll_interval_ms: 30_000,  # 30 seconds default
        consent_granted: false     # MUST be true to enable
      ]

  ## Security
  Set `consent_granted: true` only after explicit confirmation that the configured
  mailbox is used solely for this bot. The email channel can read all unread mail.
  """
  use Swarmclaw.Channel.Base
  alias Swarmclaw.SecretString
  require Logger

  @impl Swarmclaw.Channel.Behaviour
  def channel_name, do: "email"

  @impl GenServer
  def init(opts) do
    state = %{
      channel: channel_name(),
      default_agent: Keyword.get(opts, :default_agent, "default"),
      imap_host: Keyword.get(opts, :imap_host, ""),
      imap_port: Keyword.get(opts, :imap_port, 993),
      imap_ssl: Keyword.get(opts, :imap_ssl, true),
      smtp_host: Keyword.get(opts, :smtp_host, ""),
      smtp_port: Keyword.get(opts, :smtp_port, 587),
      smtp_ssl: Keyword.get(opts, :smtp_ssl, false),
      username: Keyword.get(opts, :username, ""),
      password: SecretString.wrap(Keyword.get(opts, :password, "")),
      from_name: Keyword.get(opts, :from_name, "Swarmclaw"),
      allow_from: Keyword.get(opts, :allow_from, []),
      poll_interval_ms: Keyword.get(opts, :poll_interval_ms, 30_000),
      consent_granted: Keyword.get(opts, :consent_granted, false),
      # Track processed message IDs to avoid duplicates
      seen_ids: MapSet.new()
    }

    if state.consent_granted do
      Logger.info("[email] consent granted — starting IMAP poller")
      Process.send_after(self(), :poll, 5_000)
    else
      Logger.warning("[email] consent_granted=false — polling disabled. " <>
        "Set consent_granted: true in config to enable.")
    end

    {:ok, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def send_message(state, to_address, text) do
    result = send_smtp(state, to_address, "Reply from #{state.from_name}", text)
    {result, state}
  end

  @impl Swarmclaw.Channel.Behaviour
  def handle_inbound(payload, state) do
    # Email inbound comes from the polling loop as a map with :from, :subject, :body, :message_id
    from = Map.get(payload, :from, "")
    body = Map.get(payload, :body, "")
    msg_id = Map.get(payload, :message_id, "")

    if MapSet.member?(state.seen_ids, msg_id) do
      state
    else
      if Swarmclaw.Channel.Behaviour.allowed?(state.allow_from, from) and body != "" do
        dispatch_to_agent(state, from, body)
      end
      %{state | seen_ids: MapSet.put(state.seen_ids, msg_id)}
    end
  end

  # IMAP polling tick
  @impl GenServer
  def handle_info(:poll, state) do
    new_state =
      case fetch_new_emails(state) do
        {:ok, emails} ->
          Enum.reduce(emails, state, fn email, s -> handle_inbound(email, s) end)
        {:error, reason} ->
          Logger.error("[email] IMAP poll error: #{inspect(reason)}")
          state
      end
    Process.send_after(self(), :poll, state.poll_interval_ms)
    {:noreply, new_state}
  end

  # ---- IMAP helpers (Erlang built-in IMAP via gen_tcp + SSL) ------------------

  defp fetch_new_emails(state) do
    # Uses Erlang's built-in :ssl / :gen_tcp for a minimal IMAP session.
    # Opens connection, logs in, fetches UNSEEN subjects + text bodies.
    with {:ok, sock} <- imap_connect(state),
         :ok <- imap_cmd(sock, "A001 LOGIN #{state.username} #{SecretString.expose(state.password)}", "A001 OK"),
         :ok <- imap_cmd(sock, "A002 SELECT INBOX", "A002 OK"),
         {:ok, ids} <- imap_search_unseen(sock),
         {:ok, emails} <- imap_fetch_messages(sock, ids),
         :ok <- imap_close(sock) do
      {:ok, emails}
    end
  end

  defp imap_connect(%{imap_host: host, imap_port: port, imap_ssl: true}) do
    case :ssl.connect(String.to_charlist(host), port, [verify: :verify_none], 10_000) do
      {:ok, sock} ->
        # Read greeting
        :ssl.recv(sock, 0, 5_000)
        {:ok, {:ssl, sock}}
      {:error, _} = err -> err
    end
  end

  defp imap_connect(%{imap_host: host, imap_port: port}) do
    case :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false], 10_000) do
      {:ok, sock} ->
        :gen_tcp.recv(sock, 0, 5_000)
        {:ok, {:tcp, sock}}
      {:error, _} = err -> err
    end
  end

  defp imap_close({:ssl, s}), do: :ssl.close(s)
  defp imap_close({:tcp, s}), do: :gen_tcp.close(s)

  defp imap_send({:ssl, s}, data), do: :ssl.send(s, data)
  defp imap_send({:tcp, s}, data), do: :gen_tcp.send(s, data)

  defp imap_recv({:ssl, s}), do: :ssl.recv(s, 0, 10_000)
  defp imap_recv({:tcp, s}), do: :gen_tcp.recv(s, 0, 10_000)

  defp imap_cmd(sock, cmd, expected_tag) do
    imap_send(sock, "#{cmd}\r\n")
    read_until(sock, expected_tag, "")
  end

  defp read_until(sock, tag, acc) do
    case imap_recv(sock) do
      {:ok, data} ->
        combined = acc <> data
        if String.contains?(combined, tag), do: :ok, else: read_until(sock, tag, combined)
      {:error, reason} -> {:error, reason}
    end
  end

  defp imap_search_unseen(sock) do
    imap_send(sock, "A003 SEARCH UNSEEN\r\n")
    case imap_recv(sock) do
      {:ok, data} ->
        ids =
          data
          |> String.split("\n")
          |> Enum.find_value("", fn line -> if String.starts_with?(line, "* SEARCH"), do: line end)
          |> String.replace("* SEARCH", "")
          |> String.split()
          |> Enum.filter(&(&1 =~ ~r/^\d+$/))
        {:ok, ids}
      err -> err
    end
  end

  defp imap_fetch_messages(_sock, []), do: {:ok, []}

  defp imap_fetch_messages(sock, ids) do
    id_list = Enum.join(ids, ",")
    imap_send(sock, "A004 FETCH #{id_list} (ENVELOPE BODY[TEXT])\r\n")
    {:ok, data} = read_until(sock, "A004 OK", "")
    emails = parse_fetch_response(data)
    {:ok, emails}
  end

  defp parse_fetch_response(data) do
    # Minimal parser: extract From, Subject, body text, Message-ID
    # A proper implementation would use a full IMAP parser library.
    data
    |> String.split("* ", trim: true)
    |> Enum.filter(&String.contains?(&1, "FETCH"))
    |> Enum.map(fn block ->
      from = extract_envelope_field(block, :from)
      subject = extract_envelope_field(block, :subject)
      body = extract_body_text(block)
      %{
        from: from,
        subject: subject,
        body: body,
        message_id: :erlang.unique_integer([:positive]) |> to_string()
      }
    end)
    |> Enum.filter(fn e -> e.body != "" end)
  end

  defp extract_envelope_field(block, :from) do
    # ENVELOPE returns structured data; we do a simple regex for the display form
    ~r/"([^"]+@[^"]+)"/
    |> Regex.run(block)
    |> case do
      [_, addr] -> addr
      _ -> "unknown"
    end
  end

  defp extract_envelope_field(_block, :subject), do: "(no subject)"

  defp extract_body_text(block) do
    # Extract text between last {NNN} and next )\r\n pattern
    case Regex.run(~r/\{(\d+)\}\r\n(.+)/s, block) do
      [_, size_str, rest] ->
        size = String.to_integer(size_str)
        String.slice(rest, 0, size) |> String.trim()
      _ -> ""
    end
  end

  # ---- SMTP send (using :gen_tcp / :ssl directly) ----------------------------

  defp send_smtp(state, to_address, subject, body) do
    # Uses raw SMTP; for production consider adding gen_smtp as a dependency.
    try do
      {:ok, sock} = smtp_connect(state)
      smtp_converse(sock, state, to_address, subject, body)
      smtp_close(sock)
      :ok
    rescue
      e ->
        Logger.error("[email] SMTP error: #{inspect(e)}")
        {:error, :smtp_failed}
    end
  end

  defp smtp_connect(%{smtp_host: host, smtp_port: port, smtp_ssl: true}) do
    {:ok, s} = :ssl.connect(String.to_charlist(host), port, [verify: :verify_none], 10_000)
    :ssl.recv(s, 0, 5_000)
    {:ok, {:ssl, s}}
  end

  defp smtp_connect(%{smtp_host: host, smtp_port: port}) do
    {:ok, s} = :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false], 10_000)
    :gen_tcp.recv(s, 0, 5_000)
    {:ok, {:tcp, s}}
  end

  defp smtp_close({:ssl, s}), do: :ssl.close(s)
  defp smtp_close({:tcp, s}), do: :gen_tcp.close(s)

  defp smtp_send({:ssl, s}, d), do: :ssl.send(s, d)
  defp smtp_send({:tcp, s}, d), do: :gen_tcp.send(s, d)

  defp smtp_recv({:ssl, s}), do: :ssl.recv(s, 0, 10_000)
  defp smtp_recv({:tcp, s}), do: :gen_tcp.recv(s, 0, 10_000)

  defp smtp_converse(sock, state, to_addr, subject, body) do
    smtp_send(sock, "EHLO zeroclaw\r\n")
    smtp_recv(sock)

    user64 = Base.encode64(state.username)
    pass64 = Base.encode64(SecretString.expose(state.password))
    smtp_send(sock, "AUTH LOGIN\r\n")
    smtp_recv(sock)
    smtp_send(sock, "#{user64}\r\n")
    smtp_recv(sock)
    smtp_send(sock, "#{pass64}\r\n")
    smtp_recv(sock)

    smtp_send(sock, "MAIL FROM:<#{state.username}>\r\n")
    smtp_recv(sock)
    smtp_send(sock, "RCPT TO:<#{to_addr}>\r\n")
    smtp_recv(sock)
    smtp_send(sock, "DATA\r\n")
    smtp_recv(sock)

    msg =
      "From: #{state.from_name} <#{state.username}>\r\n" <>
      "To: #{to_addr}\r\n" <>
      "Subject: #{subject}\r\n" <>
      "Content-Type: text/plain; charset=UTF-8\r\n" <>
      "\r\n" <>
      body <>
      "\r\n.\r\n"

    smtp_send(sock, msg)
    smtp_recv(sock)
    smtp_send(sock, "QUIT\r\n")
    smtp_recv(sock)
  end
end
