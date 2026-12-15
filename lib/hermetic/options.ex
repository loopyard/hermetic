defmodule Hermetic.Options do
  @moduledoc false
  # Every option `Hermetic.listen/1` and `Hermetic.connect/1` take, checked
  # in one place as they start. A misspelled key would otherwise be
  # ignored (a `secert:` is no secret at all), and a limit that is not a
  # number would compare above every number in Erlang's term order (a
  # `max_calls: "100"` is no limit at all), so both are an ArgumentError
  # naming the key. Only the key and the value of a number are ever put in
  # a message, never the options, which hold the secret.
  #
  # What each option means is in `Hermetic.connect/1` and
  # `Hermetic.listen/1`. An option that only the other side reads
  # (`max_peers:` on a client, `backoff:` on a listener) is refused too:
  # taken and ignored, it would look like a setting that is in force.

  # Milliseconds or counts that must be at least 1.
  @positive [
    :heartbeat,
    :dead_after,
    :connect_timeout,
    :send_timeout,
    :max_calls,
    :max_frame,
    :max_hello,
    :max_waiting,
    :max_send_queue,
    :call_timeout,
    :cast_timeout,
    :max_peers,
    :max_handshakes,
    :handshake_timeout,
    :backlog
  ]

  # The largest window of casts a side may say, in casts and in bytes, as
  # Hermetic.Handshake takes it.
  @max_window 1_000_000
  @max_window_bytes 1_152_921_504_606_846_976

  @other [
    # what is said
    :contract,
    :router,
    :hello,
    :assigns,
    # who may say it
    :secret,
    :authenticate,
    :authenticate_timeout,
    :identity,
    :anyone,
    # where, and over what
    :transport,
    :host,
    :port,
    :path,
    :address,
    :ip,
    :socket,
    :unencrypted,
    # limits that aren't simply positive
    :max_casts,
    :max_cast_bytes,
    :backoff,
    :shutdown_grace,
    :hibernate_after,
    # as a process, and a child of a supervisor
    :name,
    :id,
    # set by Hermetic itself on the peers a listener starts
    :role,
    :listener
  ]

  @known @positive ++ @other

  # Options only one side reads.
  @clients [:host, :backoff, :connect_timeout]
  @listeners [:max_peers, :max_handshakes, :handshake_timeout, :backlog]

  # Bytes of casts held unhandled on one connection, and bytes handed to
  # its writer and not yet written, when neither is said.
  @cast_bytes 16 * 1_048_576
  @send_queue 8 * 1_048_576

  @doc """
  `max_cast_bytes:` as said, or 16 MB, or one `max_frame:` if that is
  more. Read here by everything that needs it (the handshake announces
  it, the peer keeps to it), so the two can't differ.
  """
  @spec max_cast_bytes(keyword()) :: pos_integer()
  def max_cast_bytes(opts),
    do: Keyword.get(opts, :max_cast_bytes, at_least_a_frame(@cast_bytes, opts))

  @doc "`max_send_queue:` as said, or 8 MB, or one `max_frame:` if that is more."
  @spec max_send_queue(keyword()) :: pos_integer()
  def max_send_queue(opts),
    do: Keyword.get(opts, :max_send_queue, at_least_a_frame(@send_queue, opts))

  # With a `max_frame:` bigger than the usual queue or cast window, the
  # default for each is one frame: or the biggest message allowed could
  # never be sent, and raising one limit would mean knowing of two more.
  defp at_least_a_frame(default, opts),
    do: max(default, Hermetic.Transport.Options.max_frame(opts))

  @doc """
  `opts` as they are read: each key once, the first given (as
  `Keyword.get/2` reads it). What a child spec holds is then what is in
  force, and a `secret:` given as a function ahead of a default value
  leaves no value behind it. Anything but a keyword list is left as it
  is, for `check!/1` to refuse.
  """
  @spec given(term()) :: term()
  def given(opts) when is_list(opts) do
    if Enum.all?(opts, &match?({key, _} when is_atom(key), &1)),
      do: Enum.uniq_by(opts, &elem(&1, 0)),
      else: opts
  end

  def given(opts), do: opts

  @doc """
  `opts` with what `secret:` and `identity:` were given as (a function
  of no arguments, or `{module, function, arguments}`) called, in the
  process that needs what they give. A value is left as it is. `keys`
  says which of the two this process needs.
  """
  @spec resolve(keyword(), [:secret | :identity]) :: keyword()
  def resolve(opts, keys \\ [:secret, :identity]) do
    Enum.reduce(keys, opts, fn key, opts ->
      case Keyword.fetch(opts, key) do
        {:ok, fun} when is_function(fun, 0) ->
          Keyword.put(opts, key, fun.())

        {:ok, {m, f, a}} when is_atom(m) and is_atom(f) and is_list(a) ->
          Keyword.put(opts, key, apply(m, f, a))

        _ ->
          opts
      end
    end)
  end

  @doc "The largest `max_cast_bytes:` a side may say: 2^60."
  @spec max_window_bytes() :: pos_integer()
  def max_window_bytes, do: @max_window_bytes

  @doc """
  Raise `ArgumentError` for an option that isn't one, or a limit that
  isn't what it must be. What only the contract, the transport or the
  secret can say is checked where those are (`Hermetic.Peer.check!/1`,
  `Hermetic.Transport.private!/4`).
  """
  @spec check!(term()) :: :ok
  def check!(opts) do
    unless is_list(opts) and Enum.all?(opts, &match?({key, _} when is_atom(key), &1)),
      do: raise(ArgumentError, "options must be a keyword list")

    # A link of your own may take options of its own, which it lists.
    own = links_own(Keyword.get(opts, :transport))

    for {key, value} <- opts, key not in own, do: check!(key, value)

    # A listener's peers are started with its options and `role: :server`.
    {side, others} =
      if Keyword.get(opts, :role, :client) == :server or Keyword.has_key?(opts, :listener),
        do: {"a listener", @clients},
        else: {"a client", @listeners}

    case Enum.find(Keyword.keys(opts), &(&1 in others)) do
      nil -> :ok
      key -> raise ArgumentError, "#{key}: is not an option of #{side}"
    end
  end

  @doc "As `check!/1`, for a listener's own options."
  @spec check_listener!(term()) :: :ok
  def check_listener!(opts) when is_list(opts), do: check!(Keyword.put_new(opts, :role, :server))
  def check_listener!(_opts), do: raise(ArgumentError, "options must be a keyword list")

  defp links_own(link) when is_atom(link) and link not in [nil, :ssl, :tcp, :local, :memory] do
    if Code.ensure_loaded?(link) and function_exported?(link, :options, 0),
      do: link.options(),
      else: []
  end

  defp links_own(_link), do: []

  defp check!(key, value) when key in @positive, do: positive!(key, value)

  defp check!(:max_casts, value) do
    unless is_integer(value) and value > 0 and value <= @max_window,
      do: bad!(:max_casts, value, "an integer from 1 to #{@max_window}")
  end

  defp check!(:max_cast_bytes, value) do
    unless is_integer(value) and value > 0 and value <= @max_window_bytes,
      do: bad!(:max_cast_bytes, value, "an integer from 1 to 2^60")
  end

  defp check!(:shutdown_grace, value) do
    unless is_integer(value) and value >= 0,
      do: bad!(:shutdown_grace, value, "an integer of at least 0")
  end

  defp check!(:hibernate_after, value) do
    unless value == :infinity or (is_integer(value) and value > 0),
      do: bad!(:hibernate_after, value, "milliseconds, at least 1, or :infinity")
  end

  defp check!(:authenticate_timeout, value) do
    unless value == :infinity or (is_integer(value) and value > 0),
      do: bad!(:authenticate_timeout, value, "milliseconds, at least 1, or :infinity")
  end

  defp check!(:backoff, value) do
    case value do
      # No more than a timer can wait (2^32 - 1 ms, 49 days).
      {min, max}
      when is_integer(min) and is_integer(max) and min > 0 and max >= min and
             max <= 4_294_967_295 ->
        :ok

      _ ->
        bad!(
          :backoff,
          value,
          "{min_ms, max_ms}, both at least 1, min no more than max, max no more than 4294967295"
        )
    end
  end

  defp check!(:port, value) do
    unless value == nil or (is_integer(value) and value >= 0 and value <= 65_535),
      do: bad!(:port, value, "a port number, 0 to 65535 (0 for any, listening)")
  end

  defp check!(:anyone, value) do
    unless is_boolean(value), do: bad!(:anyone, value, "true or false")
  end

  defp check!(:authenticate, value) do
    unless value == nil or is_function(value, 1) or is_function(value, 2),
      do: raise(ArgumentError, "authenticate: must be a function of one or two arguments")
  end

  defp check!(:socket, value) do
    unless is_list(value), do: raise(ArgumentError, "socket: must be a list of socket options")
  end

  defp check!(key, _value) when key in @other, do: :ok

  defp check!(key, _value) do
    raise ArgumentError, "unknown option #{key}:" <> suggestion(key)
  end

  defp positive!(key, value) do
    unless is_integer(value) and value > 0, do: bad!(key, value, "an integer of at least 1")
  end

  # The value of a limit is safe to show: it is a limit, never the secret.
  @spec bad!(atom(), term(), String.t()) :: no_return()
  defp bad!(key, value, what) do
    shown = if is_number(value) or is_atom(value), do: inspect(value), else: "a #{kind(value)}"
    raise ArgumentError, "#{key}: must be #{what}, got #{shown}"
  end

  defp kind(value) when is_binary(value), do: "string"
  defp kind(value) when is_list(value), do: "list"
  defp kind(value) when is_tuple(value), do: "tuple"
  defp kind(value) when is_map(value), do: "map"
  defp kind(_value), do: "term"

  defp suggestion(key) do
    name = Atom.to_string(key)

    {best, score} =
      @known
      |> Enum.map(&{&1, String.jaro_distance(name, Atom.to_string(&1))})
      |> Enum.max_by(&elem(&1, 1))

    if score >= 0.8, do: " (did you mean #{best}:?)", else: ""
  end
end
