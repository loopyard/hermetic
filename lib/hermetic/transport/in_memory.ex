defmodule Hermetic.Transport.InMemory do
  @moduledoc """
  `transport: :memory`: `Hermetic.Transport.Memory` as a link, for two
  peers in one BEAM, found by `address:`.

  Nothing keeps it private but the BEAM both sides share: either can
  reach around the connection if it wants (`:sys`, a named process).
  Nothing is encrypted, and nothing leaves the node. Use it with code
  you trust.

  A listener's socket is its process and the frame cap of the ends it
  accepts, `{listen, max_frame_bytes}`.
  """

  @behaviour Hermetic.Transport

  alias Hermetic.Transport
  alias Hermetic.Transport.{Memory, Options}

  @typedoc "A listener, with the frame cap of the ends it accepts, or one end."
  @type socket :: {Memory.listen(), pos_integer()} | Memory.socket()

  @impl true
  @spec connect(term(), term(), keyword(), timeout()) ::
          {:ok, Memory.socket()} | {:error, Transport.reason()}
  def connect(_host, _port, opts, timeout) do
    Memory.connect(
      Options.option!(opts, :address),
      [packet_size: Options.max_frame(opts)] ++
        Keyword.take(Options.writes(opts), [:send_timeout]),
      timeout
    )
  end

  @impl true
  @spec listen(term(), keyword()) ::
          {:ok, {Memory.listen(), pos_integer()}} | {:error, Transport.reason()}
  def listen(_port, opts) do
    with {:ok, listen} <- Memory.listen(Options.option!(opts, :address), opts),
         do: {:ok, {listen, Options.max_frame(opts)}}
  end

  @impl true
  @spec accept({Memory.listen(), pos_integer()}, timeout()) ::
          {:ok, Memory.socket()} | {:error, Transport.reason()}
  def accept({listen, size}, timeout), do: Memory.accept(listen, size, timeout)

  @impl true
  @spec send(Memory.socket(), iodata()) :: :ok | {:error, Transport.reason()}
  defdelegate send(socket, data), to: Memory

  @impl true
  @spec recv(Memory.socket(), timeout()) :: {:ok, binary()} | {:error, Transport.reason()}
  defdelegate recv(socket, timeout), to: Memory

  @impl true
  @spec close(socket()) :: :ok
  def close({listen, _size}), do: Memory.close_listen(listen)
  def close(socket), do: Memory.close(socket)

  @impl true
  @spec next(Memory.socket()) :: :ok | {:error, Transport.reason()}
  def next(socket), do: Memory.setopts(socket, active: :once)

  @impl true
  @spec give(Memory.socket(), pid()) :: :ok | {:error, Transport.reason()}
  def give(socket, pid), do: Memory.controlling_process(socket, pid)

  @impl true
  @spec cap(Memory.socket(), pos_integer()) :: :ok | {:error, Transport.reason()}
  def cap(socket, size), do: Memory.setopts(socket, packet_size: size)

  @impl true
  @spec port({Memory.listen(), pos_integer()}) ::
          {:ok, Memory.address()} | {:error, Transport.reason()}
  def port({listen, _size}), do: Memory.address(listen)

  @impl true
  @spec classify(Memory.socket(), term()) ::
          {:data, binary()} | :closed | {:error, Transport.reason()} | :other
  def classify(socket, {:hermetic_memory, socket, data}), do: {:data, data}
  def classify(socket, {:hermetic_memory_closed, socket}), do: :closed
  def classify(socket, {:hermetic_memory_error, socket, reason}), do: {:error, reason}
  def classify(_socket, _message), do: :other

  @impl true
  @spec private!(Transport.host() | nil, keyword(), Hermetic.Transport.role()) :: :ok
  def private!(_where, _opts, _role), do: :ok
end
