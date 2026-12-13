defmodule Hermetic.Transport do
  @moduledoc """
  The socket under a peer: TCP, or TLS (`:ssl`). Frames are
  length-prefixed (`packet: 4`) and capped (`max_frame:`, default 1 MB),
  so a peer can never send half a message or an endless one.

  Sockets run in `active: :once`: a peer reads one frame, then asks for
  the next, so a flood waits in the kernel instead of in its mailbox.
  """

  @max_frame 1_048_576

  defstruct [:kind, :socket]

  @doc "Dial `host:port`. `kind` is `:tcp` or `:ssl`; `opts` are passed to it."
  def connect(kind, host, port, opts, timeout) do
    base = [:binary, packet: 4, packet_size: max_frame(opts), active: false]
    host = if is_binary(host), do: String.to_charlist(host), else: host

    case mod(kind).connect(host, port, base ++ socket_opts(opts), timeout) do
      {:ok, socket} -> {:ok, %__MODULE__{kind: kind, socket: socket}}
      {:error, _} = error -> error
    end
  end

  @doc "Listen on `port` (0 for any)."
  def listen(kind, port, opts) do
    base = [:binary, packet: 4, packet_size: max_frame(opts), active: false, reuseaddr: true]

    case mod(kind).listen(port, base ++ socket_opts(opts)) do
      {:ok, socket} -> {:ok, %__MODULE__{kind: kind, socket: socket}}
      {:error, _} = error -> error
    end
  end

  @doc "Accept the next connection, and for TLS finish its handshake."
  def accept(%__MODULE__{kind: :tcp, socket: listen}, timeout) do
    with {:ok, socket} <- :gen_tcp.accept(listen, timeout),
         do: {:ok, %__MODULE__{kind: :tcp, socket: socket}}
  end

  def accept(%__MODULE__{kind: :ssl, socket: listen}, timeout) do
    with {:ok, socket} <- :ssl.transport_accept(listen, timeout) do
      case :ssl.handshake(socket, timeout) do
        {:ok, socket} -> {:ok, %__MODULE__{kind: :ssl, socket: socket}}
        {:error, _} = error -> error
      end
    end
  end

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
  defp socket_opts(opts), do: Keyword.get(opts, :socket, [])
end
