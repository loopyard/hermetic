defmodule Hermetic.Test.Wire do
  @moduledoc """
  Hermetic's handshake by hand, for tests that say what a real peer never
  would. One copy, so a change to the handshake is a change here.
  """

  @doc "A socket to `port`, framed as Hermetic frames it."
  def open(port) do
    {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, packet: 4, active: false])
    s
  end

  @doc "A contract's fingerprint, as a client sends it."
  def print(contract), do: contract.__hermetic__(:fingerprint)

  @doc "The client's first frame."
  def hello(name, print, nonce \\ :crypto.strong_rand_bytes(32)),
    do: {:hello, revision(), name, print, nonce}

  @doc "The handshake's revision, as a real peer of this build says it."
  def revision, do: 4

  @doc """
  The window a real peer says by default: `{max_casts, max_cast_bytes}`,
  1,000 casts and 16 MB.
  """
  def window, do: {1_000, 16 * 1_048_576}

  @doc "What a client says first once it has its `:ready`: it is there."
  def here, do: :here

  def send_term(s, term), do: :gen_tcp.send(s, :erlang.term_to_binary(term))

  def recv_term(s, timeout \\ 1_000) do
    with {:ok, frame} <- :gen_tcp.recv(s, 0, timeout), do: {:ok, :erlang.binary_to_term(frame)}
  end

  @doc """
  A client by hand, holding no secret: says hello, and when welcomed
  sends `hello` (and `shape:`, nil by default, a random instance and a
  window of `window/0`, as a real client does) with its proof (nil unless
  `proof:` says otherwise). Gives the socket and what the server said
  last: `{:ready, shape}` (its shape decoded from the `{shape, window}`
  the server says, its window and proof dropped), or `{:refused, reason}`
  at either step. A `:ready` that says no window is given as
  `{:ready, {:no_window, said}}`, so no test mistakes it for one.

  Told `:ready`, it says `:here` as a real client does, so the server
  takes it for arrived and what the test sends next is read; `here:
  false` leaves that to the test.

  Options: `contract:` (whose name and fingerprint to send), `name:`,
  `print:`, `first:` (a whole first frame instead), `hello:`, `shape:`,
  `proof:`, `here:`.
  """
  def handshake(port, opts) do
    contract = Keyword.get(opts, :contract)
    name = Keyword.get_lazy(opts, :name, fn -> contract.__hermetic__(:name) end)
    print = Keyword.get_lazy(opts, :print, fn -> print(contract) end)
    first = Keyword.get(opts, :first, hello(name, print))

    s = open(port)
    :ok = send_term(s, first)

    case recv_term(s) do
      {:ok, {:welcome, _print, _hello, _nonce, _mac}} ->
        bytes =
          :erlang.term_to_binary(said(Keyword.get(opts, :hello, %{}), Keyword.get(opts, :shape)))

        :ok = send_term(s, {:proof, Keyword.get(opts, :proof), bytes})

        case recv_term(s) do
          {:ok, {:ready, bytes, _mac}} ->
            if Keyword.get(opts, :here, true), do: :ok = send_term(s, here())
            {s, {:ready, shape(:erlang.binary_to_term(bytes))}}

          {:ok, answer} ->
            {s, answer}

          error ->
            {s, error}
        end

      {:ok, other} ->
        {s, other}
    end
  end

  @doc """
  What a client sends with its proof: its hello, its shape (nil when the
  fingerprints match), its instance (random for each run) and its window.
  """
  def said(hello, shape \\ nil, instance \\ :crypto.strong_rand_bytes(16), window \\ window()),
    do: {hello, shape, instance, window}

  @doc """
  As a server by hand: read the client's hello, welcome it with the same
  fingerprint, read its proof. The test sends `ready/1` after.
  """
  def welcome(s, hello \\ %{}) do
    {:ok, {:hello, 4, _name, print, _nonce}} = recv_term(s, :infinity)

    welcome =
      {:welcome, print, :erlang.term_to_binary(hello), :crypto.strong_rand_bytes(32), nil}

    :ok = send_term(s, welcome)
    {:ok, {:proof, _mac, _bytes}} = recv_term(s, :infinity)
    :ok
  end

  defp shape({shape, {count, bytes}})
       when is_integer(count) and count > 0 and is_integer(bytes) and bytes > 0,
       do: shape

  defp shape(said), do: {:no_window, said}

  @doc """
  A server's `:ready`, unproven: with `shape` when fingerprints differ,
  and the `window` of casts it holds unhandled, `{count, bytes}` (a real
  server's default).
  """
  def ready(shape \\ nil, window \\ window()),
    do: {:ready, :erlang.term_to_binary({shape, window}), nil}

  @doc """
  What a real client says first on a connection, unasked: a hand-written
  server reads past it with `arrived/1`.
  """
  def arrived(s) do
    {:ok, :here} = recv_term(s)
    :ok
  end

  @doc """
  A heartbeat by hand: `kind` is `:ping` or `:pong`, `sent` how many casts
  this side has sent on the connection, `handled` how far it has handled
  the other side's. A hand-written peer that has done neither says 0, 0.
  """
  def beat(kind, sent \\ 0, handled \\ 0) when kind in [:ping, :pong],
    do: {kind, sent, handled}

  @doc """
  What a real peer says on its own, unasked: heartbeats, and
  acknowledgements of casts it has handled. A hand-written peer waiting
  for an answer reads past these.
  """
  def unasked?({kind, sent, handled})
      when kind in [:ping, :pong] and is_integer(sent) and is_integer(handled),
      do: true

  def unasked?({:ack, n}) when is_integer(n), do: true
  def unasked?(_), do: false
end
