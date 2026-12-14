defmodule Hermetic.Transport do
  @moduledoc """
  The socket under a peer: a Unix domain socket (`:local`) between two
  programs on one machine, TLS (`:ssl`) between machines, or plain TCP
  (`:tcp`) on loopback or a network that already encrypts. Frames are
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
  or, for plain TCP, to loopback when there is none (TLS: every address).

  ## Which one

  In one BEAM, `:memory` (`Hermetic.Transport.Memory`): the whole stack
  without a socket, trusting the BEAM both sides share. On one machine,
  `:local`: a socket file at `path:`, in a folder only
  its owner can open. The operating system is what keeps it private, so
  nothing is encrypted, and a listener refuses a folder that anyone else
  could reach. A listener replaces a socket file nothing answers on, and
  nothing else: not a file of another kind, not one a listener in this
  BEAM holds. (A listener in another program whose queue is full
  answers like nothing at all, so keep `backlog:` generous.) Off the machine, `:ssl`: always, LAN included. Plain
  `:tcp` to or from anything but loopback is refused unless you say
  `unencrypted: :network_encrypts`, which is a claim that the network
  encrypts it already (WireGuard; Fly's private network).
  """

  alias Hermetic.Transport.Memory

  @max_frame 1_048_576
  @max_hello 65_536

  defstruct [:kind, :socket]

  @typedoc "What carries a connection."
  @type kind :: :memory | :local | :tcp | :ssl

  @typedoc """
  An open connection or listening socket. A `:memory` listener's socket is
  its process and the frame cap of the ends it accepts.
  """
  @type t :: %__MODULE__{
          kind: kind(),
          socket:
            :gen_tcp.socket()
            | :ssl.sslsocket()
            | Memory.socket()
            | {Memory.listen(), pos_integer()}
        }

  @typedoc "A name or address to dial or bind."
  @type host :: String.t() | charlist() | :inet.ip_address()

  @typedoc "Where a listener is: a port, a socket file's path, or a `:memory` address."
  @type where :: :inet.port_number() | String.t() | Memory.address()

  @typedoc """
  Why a socket operation failed: what `:gen_tcp`, `:ssl` or
  `Hermetic.Transport.Memory` gave (`:ssl`'s own reasons are any term),
  `:not_tls13`, or for a `:local` listener a tuple naming the path.
  """
  @type reason :: term()

  @doc """
  Dial: `address:` in this BEAM for `:memory`, `path:` on this machine for
  `:local`, else `host:port`. `opts` are passed to the socket.
  """
  @spec connect(kind(), host() | nil, :inet.port_number() | nil, keyword(), timeout()) ::
          {:ok, t()} | {:error, reason()}
  def connect(:memory, _host, _port, opts, timeout) do
    with {:ok, socket} <-
           Memory.connect(
             option!(opts, :address),
             [packet_size: max_frame(opts)] ++ Keyword.take(writes(opts), [:send_timeout]),
             timeout
           ),
         do: {:ok, %__MODULE__{kind: :memory, socket: socket}}
  end

  def connect(:local, _host, _port, opts, timeout) do
    path = option!(opts, :path)
    base = [:binary, packet: 4, packet_size: max_frame(opts), active: false] ++ writes(opts)

    case :gen_tcp.connect({:local, path}, 0, base ++ socket_opts(opts), timeout) do
      {:ok, socket} -> {:ok, %__MODULE__{kind: :local, socket: socket}}
      {:error, _} = error -> error
    end
  end

  def connect(kind, host, port, opts, timeout) do
    base = [:binary, packet: 4, packet_size: max_frame(opts), active: false] ++ writes(opts)

    with {:ok, address} <- resolve(host),
         {:ok, from} <- from(Keyword.get(opts, :ip)) do
      case mod(kind).connect(
             address,
             port,
             base ++
               family(address) ++
               from ++ tls(kind) ++ tls_name(kind, host, opts) ++ socket_opts(opts),
             timeout
           ) do
        {:ok, socket} -> tls13(%__MODULE__{kind: kind, socket: socket})
        {:error, _} = error -> error
      end
    end
  end

  # The local address a client binds, if it names one.
  defp from(nil), do: {:ok, []}
  defp from(ip), do: with({:ok, address} <- resolve(ip), do: {:ok, [ip: address]})

  # TLS 1.3 only. What ties a handshake to its TLS session (`binding/1`)
  # is keying material exported from it, and under TLS 1.2 without the
  # extended master secret, which OTP doesn't do, two sessions can be
  # made to share that.
  defp tls(:ssl), do: [versions: [:"tlsv1.3"]]
  defp tls(_kind), do: []

  defp tls13(%__MODULE__{kind: :ssl, socket: s} = t) do
    case :ssl.connection_information(s, [:protocol]) do
      {:ok, [protocol: :"tlsv1.3"]} ->
        {:ok, t}

      _ ->
        :ssl.close(s)
        {:error, :not_tls13}
    end
  end

  defp tls13(t), do: {:ok, t}

  @doc "The address for `host`: IPv4 if it has one, else IPv6."
  @spec resolve(host()) :: {:ok, :inet.ip_address()} | {:error, :inet.posix()}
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

  @doc """
  Listen: for `:local` at `path:`, in a folder only this user can open
  (a socket file left there by a listener that is gone is replaced; one
  that something still answers on is not); else on `port` (0 for any).
  """
  @spec listen(kind(), :inet.port_number(), keyword()) :: {:ok, t()} | {:error, reason()}
  def listen(:memory, _port, opts) do
    with {:ok, listen} <- Memory.listen(option!(opts, :address), opts),
         do: {:ok, %__MODULE__{kind: :memory, socket: {listen, max_frame(opts)}}}
  end

  # One listener at a time, in this BEAM, works out whether a path is free
  # and takes it: otherwise two starting at once can each find it free,
  # and the second remove the first's socket file. A path a listener here
  # holds (its socket file, by inode, is still there) is in use however
  # busy that listener is; a connect alone can't tell a listener whose
  # queue is full from a socket file nothing listens on.
  def listen(:local, _port, opts) do
    path = option!(opts, :path)
    key = where(path)
    :global.trans({{__MODULE__, key}, self()}, fn -> claim(path, key, opts) end, [node()])
  end

  def listen(kind, port, opts) do
    base =
      [:binary, packet: 4, packet_size: max_frame(opts), active: false, reuseaddr: true] ++
        [backlog: Keyword.get(opts, :backlog, 1_024)] ++ writes(opts)

    bind =
      case Keyword.get(opts, :ip) do
        nil when kind == :tcp -> {:ok, [ip: {127, 0, 0, 1}]}
        nil -> {:ok, []}
        ip -> with {:ok, address} <- resolve(ip), do: {:ok, [ip: address] ++ family(address)}
      end

    with {:ok, bind} <- bind do
      case mod(kind).listen(port, base ++ bind ++ tls(kind) ++ socket_opts(opts)) do
        {:ok, socket} -> {:ok, %__MODULE__{kind: kind, socket: socket}}
        {:error, _} = error -> error
      end
    end
  end

  # The lock is the folder's (its device and inode), so every spelling of
  # a path in it (relative, through a symlink, in another case on a disk
  # that ignores case) waits on the same one. What a listener holds is
  # its socket file, by that file's own device and inode.
  defp where(path) do
    case File.stat(Path.dirname(path)) do
      {:ok, %{major_device: dev, inode: inode}} -> {dev, inode}
      {:error, _} -> {:unknown, Path.expand(Path.dirname(path))}
    end
  end

  defp file(path) do
    case File.lstat(path) do
      {:ok, %{major_device: dev, inode: inode}} -> {:ok, {dev, inode}}
      error -> error
    end
  end

  defp claim(path, _key, opts) do
    base =
      [:binary, packet: 4, packet_size: max_frame(opts), active: false] ++
        [backlog: Keyword.get(opts, :backlog, 1_024)] ++ writes(opts)

    dir = Path.dirname(path)

    with :ok <- private(dir),
         :ok <- held_here(path),
         :ok <- clear(path),
         {:ok, socket} <-
           :gen_tcp.listen(0, [ifaddr: {:local, path}] ++ base ++ socket_opts(opts)) do
      # The socket file is ours; the folder must be too.
      with :ok <- File.chmod(path, 0o600),
           {:ok, %{uid: mine}} <- File.lstat(path),
           {:ok, %{uid: ^mine}} <- File.stat(dir),
           {:ok, id} <- file(path) do
        {:ok, _} = Registry.register(Hermetic.Local, id, {Path.expand(path), socket})
        {:ok, %__MODULE__{kind: :local, socket: socket}}
      else
        _ ->
          :gen_tcp.close(socket)
          File.rm(path)
          {:error, {:not_private, dir, "it belongs to another user"}}
      end
    end
  end

  defp held_here(path) do
    with {:ok, id} <- file(path),
         [_ | _] <- Registry.lookup(Hermetic.Local, id) do
      {:error, {:in_use, path}}
    else
      _ -> :ok
    end
  end

  @doc """
  Stop listening. For `:local`, the socket file goes too, if it is still
  this listener's: one that another listener has since put at the path
  stays, and so do other listeners' in the same process.
  """
  @spec unlisten(t()) :: :ok | {:error, reason()}
  def unlisten(%__MODULE__{kind: :local, socket: socket} = t) do
    close(t)
    me = self()

    for id <- Registry.keys(Hermetic.Local, me),
        {^me, {path, ^socket}} <- Registry.lookup(Hermetic.Local, id) do
      with {:ok, ^id} <- file(path), do: File.rm(path)
      Registry.unregister_match(Hermetic.Local, id, {path, socket})
    end

    :ok
  end

  def unlisten(t), do: close(t)

  @doc """
  Accept the next connection. For TLS this does not do the TLS handshake;
  the process given the connection does that, with `handshake/2`.
  """
  @spec accept(t(), timeout()) :: {:ok, t()} | {:error, reason()}
  def accept(%__MODULE__{kind: kind, socket: listen}, timeout) when kind in [:tcp, :local] do
    with {:ok, socket} <- :gen_tcp.accept(listen, timeout),
         do: {:ok, %__MODULE__{kind: kind, socket: socket}}
  end

  def accept(%__MODULE__{kind: :memory, socket: {listen, size}}, timeout) do
    with {:ok, socket} <- Memory.accept(listen, size, timeout),
         do: {:ok, %__MODULE__{kind: :memory, socket: socket}}
  end

  def accept(%__MODULE__{kind: :ssl, socket: listen}, timeout) do
    with {:ok, socket} <- :ssl.transport_accept(listen, timeout),
         do: {:ok, %__MODULE__{kind: :ssl, socket: socket}}
  end

  @doc "Finish accepting a connection: for TLS, its handshake. Nothing for TCP."
  @spec handshake(t(), timeout()) :: {:ok, t()} | {:error, reason()}
  def handshake(%__MODULE__{kind: kind} = t, _timeout) when kind in [:tcp, :local, :memory],
    do: {:ok, t}

  def handshake(%__MODULE__{kind: :ssl, socket: socket} = t, timeout) do
    case :ssl.handshake(socket, timeout) do
      {:ok, socket} -> tls13(%{t | socket: socket})
      {:error, _} = error -> error
    end
  end

  @doc """
  Until the handshake is done, frames are capped at `max_hello:` (64 KB),
  so someone who hasn't proven anything can't make this side hold much.
  """
  @spec handshaking(t(), keyword()) :: :ok | {:error, reason()}
  def handshaking(t, opts), do: setopts(t, packet_size: Keyword.get(opts, :max_hello, @max_hello))

  @doc "Once the handshake is done, frames may be up to `max_frame:`."
  @spec handshaken(t(), keyword()) :: :ok | {:error, reason()}
  def handshaken(t, opts), do: setopts(t, packet_size: max_frame(opts))

  @doc """
  What ties a handshake to this connection: over TLS, keying material
  exported from the TLS session (RFC 5705), which a relay in the middle
  can't share; over TCP or a Unix socket, nothing.
  """
  @spec binding(t()) :: binary()
  def binding(%__MODULE__{kind: kind}) when kind in [:tcp, :local, :memory], do: <<>>

  def binding(%__MODULE__{kind: :ssl, socket: s}) do
    # RFC 5705 keeps "EXPORTER" labels for ones registered with IANA; an
    # unregistered label starts "EXPERIMENTAL".
    {:ok, [material]} =
      :ssl.export_key_materials(s, ["EXPERIMENTAL-hermetic"], [:no_context], [32])

    material
  end

  defp setopts(%__MODULE__{kind: kind, socket: s}, opts) when kind in [:tcp, :local],
    do: :inet.setopts(s, opts)

  defp setopts(%__MODULE__{kind: :memory, socket: s}, opts), do: Memory.setopts(s, opts)
  defp setopts(%__MODULE__{kind: :ssl, socket: s}, opts), do: :ssl.setopts(s, opts)

  @doc "Whether a listening socket is still open."
  @spec open?(t()) :: boolean()
  def open?(t), do: match?({:ok, _}, port(t))

  @doc "Where a listener is: its port, or for `:local` its path."
  @spec port(t()) :: {:ok, where()} | {:error, reason()}
  def port(%__MODULE__{kind: :tcp, socket: s}), do: :inet.port(s)

  def port(%__MODULE__{kind: :local, socket: s}),
    do: with({:ok, {:local, path}} <- :inet.sockname(s), do: {:ok, to_string(path)})

  def port(%__MODULE__{kind: :memory, socket: {listen, _}}), do: Memory.address(listen)

  def port(%__MODULE__{kind: :ssl, socket: s}),
    do: with({:ok, {_, port}} <- :ssl.sockname(s), do: {:ok, port})

  @spec send(t(), iodata()) :: :ok | {:error, reason()}
  def send(%__MODULE__{kind: :memory, socket: s}, data), do: Memory.send(s, data)
  def send(%__MODULE__{kind: kind, socket: s}, data), do: mod(kind).send(s, data)

  @spec recv(t(), timeout()) :: {:ok, binary()} | {:error, reason()}
  def recv(%__MODULE__{kind: :memory, socket: s}, timeout), do: Memory.recv(s, timeout)
  def recv(%__MODULE__{kind: kind, socket: s}, timeout), do: mod(kind).recv(s, 0, timeout)

  @spec close(t()) :: :ok | {:error, reason()}
  def close(%__MODULE__{kind: :memory, socket: {listen, _}}), do: Memory.close_listen(listen)
  def close(%__MODULE__{kind: :memory, socket: s}), do: Memory.close(s)
  def close(%__MODULE__{kind: kind, socket: s}), do: mod(kind).close(s)

  @spec next(t()) :: :ok | {:error, reason()}
  def next(%__MODULE__{kind: kind, socket: s}) when kind in [:tcp, :local],
    do: :inet.setopts(s, active: :once)

  def next(%__MODULE__{kind: :ssl, socket: s}), do: :ssl.setopts(s, active: :once)
  def next(%__MODULE__{kind: :memory, socket: s}), do: Memory.setopts(s, active: :once)

  @spec give(t(), pid()) :: :ok | {:error, reason()}
  def give(%__MODULE__{kind: :memory, socket: s}, pid), do: Memory.controlling_process(s, pid)
  def give(%__MODULE__{kind: kind, socket: s}, pid), do: mod(kind).controlling_process(s, pid)

  @doc "What a frame, a close or an error on `transport` looks like as a message."
  @spec classify(t(), term()) :: {:data, binary()} | :closed | {:error, reason()} | :other
  def classify(%__MODULE__{socket: s}, {tag, s, data}) when tag in [:tcp, :ssl, :hermetic_memory],
    do: {:data, data}

  def classify(%__MODULE__{socket: s}, {tag, s})
      when tag in [:tcp_closed, :ssl_closed, :hermetic_memory_closed],
      do: :closed

  def classify(%__MODULE__{socket: s}, {tag, s, reason})
      when tag in [:tcp_error, :ssl_error, :hermetic_memory_error],
      do: {:error, reason}

  def classify(_, _), do: :other

  defp mod(:tcp), do: :gen_tcp
  defp mod(:local), do: :gen_tcp
  defp mod(:ssl), do: :ssl

  @doc """
  Whether plain TCP between these addresses would cross a network: it
  doesn't when `host` (or a listener's `ip`) is loopback. Names other
  than "localhost" count as crossing one, since a name can point anywhere.
  """
  @spec loopback?(host() | nil) :: boolean()
  def loopback?(nil), do: false
  def loopback?("localhost"), do: true
  def loopback?(~c"localhost"), do: true
  def loopback?({127, _, _, _}), do: true
  def loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  def loopback?(address) when is_tuple(address), do: false

  def loopback?(host) when is_binary(host) or is_list(host) do
    case :inet.parse_address(to_charlist(host)) do
      {:ok, address} -> loopback?(address)
      {:error, _} -> false
    end
  end

  @doc """
  Raise unless `opts` keep the link private: `:local` and `:ssl` do;
  `:tcp` does on loopback, and elsewhere only with
  `unencrypted: :network_encrypts`. `where` is the `host:` dialled, or a
  listener's `ip:` (nil, for TCP, binds loopback).
  """
  @spec private!(kind(), host() | nil, keyword(), Hermetic.Contract.role()) :: :ok
  def private!(kind, where, opts, role) do
    socket!(kind, socket_opts(opts), role)
    plain!(kind, where, opts, role)
  end

  defp plain!(:tcp, where, opts, role) do
    cond do
      Keyword.get(opts, :unencrypted) == :network_encrypts -> :ok
      role == :server and where == nil -> :ok
      loopback?(where) -> :ok
      true -> raise ArgumentError, unencrypted(role, where)
    end
  end

  defp plain!(kind, _where, _opts, _role) when kind in [:memory, :local, :ssl], do: :ok

  defp plain!(kind, _where, _opts, _role),
    do:
      raise(
        ArgumentError,
        "transport must be :memory, :local, :ssl or :tcp, got #{inspect(kind)}"
      )

  # Where a listener binds is said with ip:, which the plaintext rule
  # checks, never in socket:, which it doesn't (and which the socket would
  # take over ip:). TLS is 1.3, so socket: may not offer anything else.
  defp socket!(kind, socket, role) do
    if role == :server and kind in [:tcp, :ssl] and
         (Keyword.has_key?(socket, :ip) or Keyword.has_key?(socket, :ifaddr)),
       do:
         raise(
           ArgumentError,
           "say where to listen with ip:, not in socket: (#{inspect(Keyword.take(socket, [:ip, :ifaddr]))})"
         )

    # Every versions: given, since :ssl takes the last and Keyword.get the first.
    asked = Keyword.get_values(socket, :versions)

    if kind == :ssl and Enum.any?(asked, &(&1 != [:"tlsv1.3"])),
      do:
        raise(
          ArgumentError,
          "Hermetic speaks TLS 1.3 only; socket: asks for #{inspect(asked)}"
        )

    :ok
  end

  defp unencrypted(role, where) do
    verb = if role == :server, do: "listen on", else: "dial"

    "plain TCP would #{verb} #{inspect(where)} unencrypted. Use transport: :ssl between " <>
      "machines, LAN included, or :local between programs on one machine. If the network " <>
      "itself encrypts (WireGuard, Fly's private network), say unencrypted: :network_encrypts."
  end

  # Only its owner may open the folder a socket is in: then only they can
  # reach the socket, which is all that keeps it private.
  defp private(dir) do
    case File.stat(dir) do
      {:ok, %File.Stat{type: :directory, mode: mode}} ->
        if Bitwise.band(mode, 0o077) == 0,
          do: :ok,
          else: {:error, {:not_private, dir, "chmod 700 it: others may open it"}}

      {:ok, _} ->
        {:error, {:not_a_directory, dir}}

      {:error, reason} ->
        {:error, {reason, dir}}
    end
  end

  # A socket file left by a listener that is gone is removed. Anything
  # else at the path (a file, a folder, a socket something answers on) is
  # left alone, and the listener doesn't start.
  defp clear(path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        :ok

      {:ok, %File.Stat{type: :other}} ->
        case :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 500) do
          {:ok, socket} ->
            :gen_tcp.close(socket)
            {:error, {:in_use, path}}

          {:error, _} ->
            case File.rm(path) do
              :ok -> :ok
              {:error, :enoent} -> :ok
              {:error, reason} -> {:error, {reason, path}}
            end
        end

      {:ok, _} ->
        {:error, {:not_a_socket, path}}

      {:error, reason} ->
        {:error, {reason, path}}
    end
  end

  @doc false
  # An option that must be given. Missing, it is named alone: Keyword.fetch!
  # would print every option, the secret too.
  @spec option!(keyword(), atom()) :: term()
  def option!(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> value
      :error -> raise ArgumentError, "missing option #{key}:"
    end
  end

  defp max_frame(opts), do: Keyword.get(opts, :max_frame, @max_frame)

  defp writes(opts) do
    timeout = Keyword.get(opts, :send_timeout, Keyword.get(opts, :dead_after, 45_000))
    [send_timeout: timeout, send_timeout_close: true]
  end

  defp socket_opts(opts), do: Keyword.get(opts, :socket, [])
end
