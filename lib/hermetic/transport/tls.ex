defmodule Hermetic.Transport.TLS do
  @moduledoc """
  `transport: :ssl`: TLS between machines, always, LAN included.

  TLS encrypts, and the certificate says who the server is (checked
  against the name dialled, not the address). It is TLS 1.3 only: what
  ties a handshake to its TLS session (`binding/1`) is keying material
  exported from it (RFC 5705), and under TLS 1.2 without the extended
  master secret, which OTP doesn't do, two sessions can be made to share
  that. A `socket:` that offers any other version is refused, and so is
  a session that comes up as anything else (`:not_tls13`).

  Accepting a connection does not wait for its TLS handshake: `accept/2`
  takes the connection, and `handshake/2` finishes it, in the process
  that will own it. One client that connects and says nothing holds up
  only itself. A listener with no `ip:` binds every address.
  """

  @behaviour Hermetic.Transport

  alias Hermetic.Transport
  alias Hermetic.Transport.{Options, TCP}

  @tls13 [versions: [:"tlsv1.3"]]

  @impl true
  @spec connect(Transport.host(), :inet.port_number(), keyword(), timeout()) ::
          {:ok, :ssl.sslsocket()} | {:error, Transport.reason()}
  def connect(host, port, opts, timeout) do
    with {:ok, socket} <- TCP.dial(:ssl, host, port, @tls13 ++ name(host, opts), opts, timeout),
         do: tls13(socket)
  end

  # TLS checks the certificate against the name dialled, not the address.
  defp name(host, opts) when is_binary(host) do
    cond do
      Keyword.has_key?(Options.socket(opts), :server_name_indication) -> []
      match?({:ok, _}, :inet.parse_address(to_charlist(host))) -> []
      true -> [server_name_indication: String.to_charlist(host)]
    end
  end

  defp name(_host, _opts), do: []

  defp tls13(socket) do
    case :ssl.connection_information(socket, [:protocol]) do
      {:ok, [protocol: :"tlsv1.3"]} ->
        {:ok, socket}

      _ ->
        :ssl.close(socket)
        {:error, :not_tls13}
    end
  end

  @impl true
  @spec listen(:inet.port_number(), keyword()) ::
          {:ok, :ssl.sslsocket()} | {:error, Transport.reason()}
  def listen(port, opts), do: TCP.bind(:ssl, port, [], @tls13, opts)

  @impl true
  @spec accept(:ssl.sslsocket(), timeout()) ::
          {:ok, :ssl.sslsocket()} | {:error, Transport.reason()}
  def accept(listen, timeout), do: :ssl.transport_accept(listen, timeout)

  @impl true
  @spec handshake(:ssl.sslsocket(), timeout()) ::
          {:ok, :ssl.sslsocket()} | {:error, Transport.reason()}
  def handshake(socket, timeout) do
    with {:ok, socket} <- :ssl.handshake(socket, timeout), do: tls13(socket)
  end

  @impl true
  @spec send(:ssl.sslsocket(), iodata()) :: :ok | {:error, Transport.reason()}
  def send(socket, data), do: :ssl.send(socket, data)

  @impl true
  @spec recv(:ssl.sslsocket(), timeout()) :: {:ok, binary()} | {:error, Transport.reason()}
  def recv(socket, timeout), do: :ssl.recv(socket, 0, timeout)

  @impl true
  @spec close(:ssl.sslsocket()) :: :ok | {:error, Transport.reason()}
  def close(socket), do: :ssl.close(socket)

  @impl true
  @spec next(:ssl.sslsocket()) :: :ok | {:error, Transport.reason()}
  def next(socket), do: :ssl.setopts(socket, active: :once)

  @impl true
  @spec give(:ssl.sslsocket(), pid()) :: :ok | {:error, Transport.reason()}
  def give(socket, pid), do: :ssl.controlling_process(socket, pid)

  @impl true
  @spec cap(:ssl.sslsocket(), pos_integer()) :: :ok | {:error, Transport.reason()}
  def cap(socket, size), do: :ssl.setopts(socket, packet_size: size)

  @impl true
  @spec port(:ssl.sslsocket()) :: {:ok, :inet.port_number()} | {:error, Transport.reason()}
  def port(listen), do: with({:ok, {_, port}} <- :ssl.sockname(listen), do: {:ok, port})

  @impl true
  @spec binding(:ssl.sslsocket()) :: binary()
  def binding(socket) do
    # RFC 5705 keeps "EXPORTER" labels for ones registered with IANA; an
    # unregistered label starts "EXPERIMENTAL".
    {:ok, [material]} =
      :ssl.export_key_materials(socket, ["EXPERIMENTAL-hermetic"], [:no_context], [32])

    material
  end

  @impl true
  @spec identity(:ssl.sslsocket()) :: %{certificate: binary() | nil}
  def identity(socket) do
    case :ssl.peercert(socket) do
      {:ok, der} -> %{certificate: der}
      {:error, _} -> %{certificate: nil}
    end
  end

  @impl true
  @spec classify(:ssl.sslsocket(), term()) ::
          {:data, binary()} | :closed | {:error, Transport.reason()} | :other
  def classify(socket, {:ssl, socket, data}), do: {:data, data}
  def classify(socket, {:ssl_closed, socket}), do: :closed
  def classify(socket, {:ssl_error, socket, reason}), do: {:error, reason}
  def classify(_socket, _message), do: :other

  @impl true
  @spec private!(Transport.host() | nil, keyword(), Hermetic.Contract.role()) :: :ok
  def private!(_where, opts, role) do
    Options.bind_with_ip!(opts, role)

    # Every versions: given, since :ssl takes the last and Keyword.get the first.
    asked = Keyword.get_values(Options.socket(opts), :versions)

    if Enum.any?(asked, &(&1 != [:"tlsv1.3"])),
      do: raise(ArgumentError, "Hermetic speaks TLS 1.3 only; socket: asks for #{inspect(asked)}")

    :ok
  end
end
