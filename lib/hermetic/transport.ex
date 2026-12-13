defmodule Hermetic.Transport do
  @moduledoc """
  The socket under a peer: TCP, or TLS (`:ssl`). Frames are
  length-prefixed (`packet: 4`) and capped (`max_frame:`, default 1 MB),
  so a peer can never send half a message or an endless one.

  Sockets run in `active: :once`: a peer reads one frame, then asks for
  the next, so a flood waits in the kernel instead of in its mailbox.

  A write that cannot finish in `send_timeout:` (default: `dead_after:`,
  45 s) closes the socket, so a peer whose other end stopped reading is
  not stuck in a write forever. A listener queues up to `backlog:` (1,024)
  connections not yet accepted.

  Accepting a TLS connection does not wait for its TLS handshake:
  `accept/2` takes the connection, and `handshake/2` finishes it, in the
  process that will own it. One client that connects and says nothing
  holds up only itself.

  Names resolve to IPv4 when they have an IPv4 address and to IPv6
  otherwise, so a name with only an IPv6 address (Fly's `*.internal`)
  works without saying so. A listener binds to `ip:`, an address or a
  name for one (on Fly, `"fly-local-6pn"` for the private network only),
  or to every address when there is none.
  """

  @max_frame 1_048_576
  @max_hello 65_536

  defstruct [:kind, :socket]

  @doc "Dial `host:port`. `kind` is `:tcp` or `:ssl`; `opts` are passed to it."
  def connect(kind, host, port, opts, timeout) do
    base = [:binary, packet: 4, packet_size: max_frame(opts), active: false] ++ writes(opts)

    with {:ok, address} <- resolve(host) do
      case mod(kind).connect(
             address,
             port,
             base ++ family(address) ++ tls_name(kind, host, opts) ++ socket_opts(opts),
             timeout
           ) do
        {:ok, socket} -> {:ok, %__MODULE__{kind: kind, socket: socket}}
        {:error, _} = error -> error
      end
    end
  end

  @doc "The address for `host`: IPv4 if it has one, else IPv6."
  def resolve(host) when is_tuple(host), do: {:ok, host}

  def resolve(host) when is_binary(host) or is_list(host) do
    host = to_charlist(host)

    case :inet.parse_address(host) do
      {:ok, address} ->
        {:ok, address}

      {:error, _} ->
        with {:error, _} <- :inet.getaddr(host, :inet), do: :inet.getaddr(host, :inet6)
    end
  end

  defp family(address) when tuple_size(address) == 8, do: [:inet6]
  defp family(_address), do: []

  # TLS checks the certificate against the name dialled, not the address.
  defp tls_name(:ssl, host, opts) when is_binary(host) do
    cond do
      Keyword.has_key?(socket_opts(opts), :server_name_indication) -> []
      match?({:ok, _}, :inet.parse_address(to_charlist(host))) -> []
      true -> [server_name_indication: String.to_charlist(host)]
    end
  end

  defp tls_name(_kind, _host, _opts), do: []

  @doc "Listen on `port` (0 for any)."
  def listen(kind, port, opts) do
    base =
      [:binary, packet: 4, packet_size: max_frame(opts), active: false, reuseaddr: true] ++
        [backlog: Keyword.get(opts, :backlog, 1_024)] ++ writes(opts)

    bind =
      case Keyword.get(opts, :ip) do
        nil -> {:ok, []}
        ip -> with {:ok, address} <- resolve(ip), do: {:ok, [ip: address] ++ family(address)}
      end

    with {:ok, bind} <- bind do
      case mod(kind).listen(port, base ++ bind ++ socket_opts(opts)) do
        {:ok, socket} -> {:ok, %__MODULE__{kind: kind, socket: socket}}
        {:error, _} = error -> error
      end
    end
  end

  @doc """
  Accept the next connection. For TLS this does not do the TLS handshake;
  the process given the connection does that, with `handshake/2`.
  """
  def accept(%__MODULE__{kind: :tcp, socket: listen}, timeout) do
    with {:ok, socket} <- :gen_tcp.accept(listen, timeout),
         do: {:ok, %__MODULE__{kind: :tcp, socket: socket}}
  end

  def accept(%__MODULE__{kind: :ssl, socket: listen}, timeout) do
    with {:ok, socket} <- :ssl.transport_accept(listen, timeout),
         do: {:ok, %__MODULE__{kind: :ssl, socket: socket}}
  end

  @doc "Finish accepting a connection: for TLS, its handshake. Nothing for TCP."
  def handshake(%__MODULE__{kind: :tcp} = t, _timeout), do: {:ok, t}

  def handshake(%__MODULE__{kind: :ssl, socket: socket} = t, timeout) do
    case :ssl.handshake(socket, timeout) do
      {:ok, socket} -> {:ok, %{t | socket: socket}}
      {:error, _} = error -> error
    end
  end

  @doc """
  Until the handshake is done, frames are capped at `max_hello:` (64 KB),
  so someone who hasn't proven anything can't make this side hold much.
  """
  def handshaking(t, opts), do: setopts(t, packet_size: Keyword.get(opts, :max_hello, @max_hello))

  @doc "Once the handshake is done, frames may be up to `max_frame:`."
  def handshaken(t, opts), do: setopts(t, packet_size: max_frame(opts))

  @doc """
  What ties a handshake to this connection: over TLS, keying material
  exported from the TLS session (RFC 5705), which a relay in the middle
  can't share; over TCP, nothing.
  """
  def binding(%__MODULE__{kind: :tcp}), do: <<>>

  def binding(%__MODULE__{kind: :ssl, socket: s}) do
    {:ok, [material]} = :ssl.export_key_materials(s, ["EXPORTER-hermetic"], [:no_context], [32])
    material
  end

  defp setopts(%__MODULE__{kind: :tcp, socket: s}, opts), do: :inet.setopts(s, opts)
  defp setopts(%__MODULE__{kind: :ssl, socket: s}, opts), do: :ssl.setopts(s, opts)

  @doc "Whether a listening socket is still open."
  def open?(t), do: match?({:ok, _}, port(t))

  def port(%__MODULE__{kind: :tcp, socket: s}), do: :inet.port(s)

  def port(%__MODULE__{kind: :ssl, socket: s}),
    do: with({:ok, {_, port}} <- :ssl.sockname(s), do: {:ok, port})

  def send(%__MODULE__{kind: kind, socket: s}, data), do: mod(kind).send(s, data)
  def recv(%__MODULE__{kind: kind, socket: s}, timeout), do: mod(kind).recv(s, 0, timeout)
  def close(%__MODULE__{kind: kind, socket: s}), do: mod(kind).close(s)
  def next(%__MODULE__{kind: :tcp, socket: s}), do: :inet.setopts(s, active: :once)
  def next(%__MODULE__{kind: :ssl, socket: s}), do: :ssl.setopts(s, active: :once)
  def give(%__MODULE__{kind: kind, socket: s}, pid), do: mod(kind).controlling_process(s, pid)

  @doc "What a frame, a close or an error on `transport` looks like as a message."
  def classify(%__MODULE__{socket: s}, {tag, s, data}) when tag in [:tcp, :ssl], do: {:data, data}

  def classify(%__MODULE__{socket: s}, {tag, s}) when tag in [:tcp_closed, :ssl_closed],
    do: :closed

  def classify(%__MODULE__{socket: s}, {tag, s, reason}) when tag in [:tcp_error, :ssl_error],
    do: {:error, reason}

  def classify(_, _), do: :other

  defp mod(:tcp), do: :gen_tcp
  defp mod(:ssl), do: :ssl

  defp max_frame(opts), do: Keyword.get(opts, :max_frame, @max_frame)

  defp writes(opts) do
    timeout = Keyword.get(opts, :send_timeout, Keyword.get(opts, :dead_after, 45_000))
    [send_timeout: timeout, send_timeout_close: true]
  end

  defp socket_opts(opts), do: Keyword.get(opts, :socket, [])
end
