defmodule Hermetic.Handshake do
  @moduledoc false
  # The handshake, both sides of it, and every proof Hermetic makes or
  # checks. It speaks only to the transport it is given: what the server
  # does with a client that has proven itself (`authenticate:`, registering
  # with its listener) is passed in as functions, and what a side does with
  # the result (telemetry, refusing, coming up) is `Hermetic.Peer`'s.
  #
  # ## On the wire
  #
  #     client -> server   {:hello, 5, protocol, versions, nonce}
  #     server -> client   {:welcome, version, versions, hello_bytes, nonce, proof}
  #                        | {:refused, reason}
  #     client -> server   {:proof, proof, bytes of {hello, instance, window}}
  #     server -> client   {:ready, bytes of window, proof}
  #                        | {:refused, reason} | {:refused, :replaced, proof}
  #
  # where `protocol` is the name of what the two applications speak
  # (`protocol:`), `versions` the versions of it a side speaks
  # (`versions:`), as 32-bit integers one after another, smallest first,
  # at most 32 of them, and `version` the one the server picked: the
  # highest both speak. `window` is `{max_casts, max_cast_bytes}`: how
  # many casts, and how many bytes of them as they come on the wire, the
  # side that says it holds unhandled (`Hermetic.Casts`).
  #
  # then the first frame on the connection, which the server waits for
  # before it takes the client's id from whoever held it:
  #
  #     client -> server   :here
  #
  # and once the connection is up, one frame more is proven:
  #
  #     server -> client   {:replaced, proof}
  #
  # The `5` is the handshake's own revision. Each hello travels as the bytes
  # of its term, so its proof can be checked before it is decoded. Until the
  # handshake is done, frames are capped at `max_hello_bytes:` (64 KB), and nothing
  # from a side that hasn't proven itself is decoded: its frames are read as
  # bytes (`Hermetic.Frame`), which is why the versions travel as bytes.
  #
  # Every proof is an HMAC-SHA256 with the shared `secret:` over a label,
  # the transcript T, and the bytes the frame carries:
  # `hmac(secret, "hermetic " <> label <> <<0>> <> <<byte_size(T)::32>> <> T <> bytes)`.
  # T is the canonical bytes (`Hermetic.Canonical`) of the handshake's
  # revision, the protocol's name, the versions the client said, the
  # versions the server said, the version picked, the client's and the
  # server's nonces, and over TLS the TLS session's exporter
  # (`Hermetic.Transport.binding/1`; empty otherwise). So no proof can be
  # replayed into another handshake; someone in the middle can't take a
  # version out of either list to make the two speak an older one, nor
  # change the one picked; over TLS a proof made on one connection is no
  # use on another; and no proof made under one revision passes under
  # another. Each
  # label is used for one frame only, so no proof passes as another's.
  # Without a secret there are no proofs: each is `nil`, and anything is
  # accepted, so what keeps the versions from being changed on the way is
  # then the link alone (TLS).
  #
  # `secret:` may be a list, to change a secret without stopping anything.
  # A server proves with the first. A client takes a welcome proven with
  # any of its own, and uses that one for the rest of the connection. So
  # give every client the new secret beside the old, then change the
  # server's, then take the old one away.
  #
  # **hello** proves nothing. It names the protocol and the handshake's
  # revision, and carries the versions the client speaks and a fresh
  # nonce. A wrong name is refused `:wrong_protocol`, a different revision
  # `:handshake`, and a client with no version the server speaks
  # `:no_common_version`.
  #
  # **welcome** (label `server`) covers T and the server's hello as bytes.
  # It says the version the server picked and the versions it speaks. The
  # server proves itself first: the client decodes nothing of the
  # server's, and sends nothing of its own, until this proof holds. Then
  # the client checks the pick is the highest version in both lists
  # (`:wrong_version` otherwise), and its own `authenticate:`, if it has
  # one, sees the server's hello, proven, and can turn the server down
  # before the client says anything more: the handshake doesn't name the
  # server, so this is how a client knows it reached the one it meant.
  #
  # **proof** (label `client`) covers T and the bytes of the client's hello,
  # its `instance` (random for each run of a client, so a listener knows a
  # run it has replaced) and its window. The server decodes those bytes
  # only once the proof holds.
  #
  # **ready** (label `ready`) covers T and the bytes of the server's
  # window.
  #
  # **here** proves nothing by itself: it is the first frame on a
  # connection whose handshake is done, sent by the peer
  # (`Hermetic.Peer.Core`), not here. A server's handshake can finish
  # after its client gave up on it (a slow `authenticate:`, a `:ready`
  # that came too late); a server that took the id then would evict the
  # connection the client is really on. So `server/4` only asks whether
  # the run may come in (`callbacks.admit`), and the id is taken when
  # `:here` is read. Over TLS only the client that did this handshake can
  # say it. Over plain TCP, whoever can write to the connection can, as
  # they can say anything else after the handshake: see docs/security.md.
  #
  # **refused** is bare, and taken as no more than a failed dial, except for
  # `{:refused, :replaced, proof}` (label `refused`, over T and
  # `"replaced"`): it stops a client for good, so it is believed only under
  # the server's proof, and only after the client's proof. One said bare,
  # or before the welcome, is `{:refused_before_proof, :replaced}`.
  #
  # **replaced** on a live connection (label `replaced`, over T and `""`)
  # stops a client for good too, so it is believed only under the server's
  # proof over that connection's handshake; see `replaced_frame/2` and
  # `replaced?/3`.
  #
  # ## Who does what
  #
  # `client/4` and `server/4` close the transport on every failure, and
  # leave it open on success. What they give says which secret the
  # connection was proven with as its place in `secret:` (0 for the first),
  # never the secret: what they give goes to the peer in a message, and a
  # message can be printed in a crash report. The one function either runs that isn't
  # passed in is the client's `authenticate:` from its options, run as the
  # server's is, in a process of its own within `authenticate_timeout:`. `server/4` sends nothing when it fails: it
  # says what to refuse with, `{:refuse, frame, reason}`, and the peer sends
  # `frame`, says `reason` to `:telemetry`, and closes.

  alias Hermetic.{Callback, Canonical, Codec, Frame, Options, Transport}

  @hello_ms 5_000

  # The handshake's own revision, first in the client's hello and first in
  # T, so every proof covers it. A change to the handshake, or to what
  # either side says once it is up, gets a new number, and a peer that
  # doesn't know it is refused (`:handshake`) instead of misread.
  #   2: the window of casts is a count.
  #   3: the window is {count, bytes}; calls carry their deadline and can
  #      be cancelled ({:call, ref, message, left}, {:cancel, ref}); the
  #      revision is in T.
  #   4: the client's first frame after :ready is :here, and the server
  #      takes its id (replacing whoever held it) only on reading it.
  #   5: a protocol's name and versions in place of a contract's name and
  #      fingerprint: the hello says the versions the client speaks, the
  #      welcome the one picked and the server's, all of it in T. No
  #      shapes travel.
  @revision 5
  @any 0xFFFFFFFF

  # How many versions a side may say it speaks, how big one may be (what
  # `Hermetic.Frame` reads as an integer), and how long a protocol's name.
  @max_versions 32
  @max_version 0x7FFFFFFF
  @max_name 255

  @typedoc "What both sides' proofs cover: canonical bytes, see the moduledoc."
  @type transcript :: binary()
  @typedoc "A version of a protocol, as `versions:` lists them."
  @type version :: pos_integer()
  @typedoc "How many casts, and how many bytes of them, a side says it holds unhandled."
  @type window :: {pos_integer(), pos_integer()}
  @typedoc "The server's side effects, run once the client has proven itself."
  @type callbacks :: %{
          authenticate: (map() -> {:ok, term(), map()} | {:error, term()}),
          admit: (term(), binary() | nil -> :ok | {:error, term()})
        }

  # ---- the client ----

  @doc """
  How many versions `versions:` may list, the biggest one may be, and how
  many bytes a protocol's name may be: `{versions, version, name}`.
  """
  @spec limits() :: {pos_integer(), pos_integer(), pos_integer()}
  def limits, do: {@max_versions, @max_version, @max_name}

  @doc """
  The client's side, on a transport just connected: says hello with the
  versions it speaks, checks the server's proof and the version it
  picked, and only then decodes the server's hello and sends its own,
  with `instance`. Reads within `connect_timeout:` (5 s) a step. Closes
  the transport on every failure.

  With `authenticate:` in `opts`, `fn server_hello -> :ok | {:error,
  reason} end`, the server's hello is checked with it after the server's
  proof and before the client's hello goes: anything but `:ok` is
  `{:error, {:server_refused, reason}}` (`:raised` for one that raised,
  `:timeout` past `authenticate_timeout:`), and nothing more is sent.

  `{:error, {:refused, :replaced}}` is a refusal under the server's proof,
  and stops a client for good; `{:error, {:refused_before_proof,
  :replaced}}` is one that proved nothing, and is a failed dial like any
  other.
  """
  @spec client(Transport.t(), keyword() | struct(), map(), binary()) ::
          {:ok,
           %{
             version: version(),
             their_hello: map(),
             transcript: transcript(),
             window: window(),
             secret: non_neg_integer()
           }}
          | {:error, term()}
  def client(t, opts, hello, instance) do
    timeout = Options.get(opts, :connect_timeout)
    name = Options.get(opts, :protocol)
    versions = Options.get(opts, :versions)
    nonce = :crypto.strong_rand_bytes(32)

    with :ok <- Transport.handshaking(t, Options.get(opts, :max_hello_bytes)) |> close_on_error(t),
         :ok <- Transport.send(t, Codec.encode({:hello, @revision, name, pack(versions), nonce})),
         {:ok, frame} <- recv_or_close(t, timeout),
         {:ok, version, their_versions, theirs, their_nonce, mac} <- welcomed(t, frame),
         transcript =
           transcript(t, name, versions, their_versions, version, nonce, their_nonce),
         {:ok, which} <- held(secrets(opts), transcript, theirs, mac) |> refuse_on_error(t),
         secret = Enum.at(secrets(opts), which),
         :ok <- picked(version, versions, their_versions) |> refuse_on_error(t),
         {:ok, their} <- open(theirs) |> refuse_on_error(t),
         :ok <- intended(opts, t, their) |> refuse_on_error(t),
         mine = Codec.encode({hello, instance, window(opts)}),
         proof = {:proof, mac(secret, :client, transcript, mine), mine},
         :ok <- Transport.send(t, Codec.encode(proof)),
         {:ok, frame} <- recv_or_close(t, timeout),
         {:ok, answer} <- decode_or_close(t, frame) do
      case answer do
        {:ready, bytes, mac} when is_binary(bytes) ->
          with :ok <- proven(secret, :ready, transcript, bytes, mac),
               {:ok, said} <- Codec.decode(bytes),
               {:ok, window} <- windowed(said) do
            {:ok,
             %{
               version: version,
               their_hello: their,
               transcript: transcript,
               window: window,
               secret: which
             }}
          else
            {:error, reason} -> refuse(t, reason)
          end

        # Being told it was replaced stops a client for good, so it is
        # believed only under the server's proof, made over this
        # handshake. Bare, anyone on the path could have said it (having
        # passed the real welcome along), and the client dials again.
        {:refused, :replaced, mac} ->
          case proven(secret, :refused, transcript, "replaced", mac) do
            :ok -> refuse(t, {:refused, :replaced})
            {:error, _} -> refuse(t, {:refused_before_proof, :replaced})
          end

        {:refused, :replaced} ->
          refuse(t, {:refused_before_proof, :replaced})

        {:refused, reason} when is_atom(reason) ->
          refuse(t, {:refused, reason})

        _ ->
          refuse(t, :not_ready)
      end
    end
  end

  # The version a server picked is the highest both sides speak, as this
  # side works it out from the two lists: a server that picks another is
  # not taken at its word.
  defp picked(version, mine, theirs) do
    if highest(mine, theirs) == {:ok, version}, do: :ok, else: {:error, :wrong_version}
  end

  # The highest version in both lists, each smallest first.
  defp highest(mine, theirs) do
    case Enum.filter(mine, &(&1 in theirs)) do
      [] -> :error
      common -> {:ok, List.last(common)}
    end
  end

  # The versions a side speaks, as they travel: 32 bits each, smallest
  # first. Bytes, so a side that has proven nothing yet is read without
  # being decoded (Hermetic.Frame).
  defp pack(versions), do: for(v <- versions, into: <<>>, do: <<v::32>>)

  # Read back: one to @max_versions of them, each a positive integer, each
  # bigger than the one before, so a list has one form on the wire.
  defp unpack(bytes) when rem(byte_size(bytes), 4) == 0 do
    versions = for <<v::32 <- bytes>>, do: v

    if versions != [] and length(versions) <= @max_versions and ascending?(versions, 0),
      do: {:ok, versions},
      else: :error
  end

  defp unpack(_bytes), do: :error

  defp ascending?([], _last), do: true

  defp ascending?([v | rest], last),
    do: v > last and v <= @max_version and ascending?(rest, v)

  # Whether this is the server the client meant, by its hello, proven and
  # checked to be plain data: before anything of the client's goes.
  defp intended(opts, t, their) do
    case Options.get(opts, :authenticate) do
      nil ->
        :ok

      fun ->
        fun = Callback.identified(fun, t, opts)

        case Callback.run(fun, their, Callback.timeout(opts), "connect's authenticate") do
          {:ok, :ok} -> :ok
          {:ok, {:error, reason}} -> {:error, {:server_refused, reason}}
          {:ok, _} -> {:error, {:server_refused, :not_allowed}}
          {:error, reason} -> {:error, {:server_refused, reason}}
        end
    end
  end

  # How many casts, and how many bytes of them, this side holds unhandled
  # (`max_casts:`, `max_cast_bytes:`): the window the other side's casts
  # keep within (`Hermetic.Casts`). Each side says its own, under its
  # proof; the other keeps within the smaller of it and its own limits.
  @max_window 1_000_000
  @max_window_bytes Options.max_window_bytes()
  defp window(opts),
    do: {Options.get(opts, :max_casts), Options.get(opts, :max_cast_bytes)}

  defguardp window?(window)
            when is_tuple(window) and tuple_size(window) == 2 and
                   is_integer(elem(window, 0)) and elem(window, 0) > 0 and
                   elem(window, 0) <= @max_window and is_integer(elem(window, 1)) and
                   elem(window, 1) > 0 and elem(window, 1) <= @max_window_bytes

  defp windowed(window) when window?(window), do: {:ok, window}
  defp windowed(_said), do: {:error, :not_ready}

  # Read as bytes: the server hasn't proven itself yet, so nothing of its
  # is decoded (see Hermetic.Frame).
  defp welcomed(t, frame) do
    welcome = [
      {:atom, :welcome},
      :int,
      {:binary, 4, 4 * @max_versions},
      {:binary, 0, @any},
      {:binary, 32, 32},
      {:mac, 64}
    ]

    with :error <- Frame.read(frame, welcome),
         :error <- Frame.read(frame, [{:atom, :refused}, :atom]) do
      refuse(t, :not_a_welcome)
    else
      {:ok, {:welcome, version, versions, hello, nonce, mac}} ->
        case unpack(versions) do
          {:ok, versions} -> {:ok, version, versions, hello, nonce, mac}
          :error -> refuse(t, :not_a_welcome)
        end

      # A real server refuses :replaced only after the client's proof, so
      # one before the welcome is from whoever answered the dial, proven
      # nothing, and is not taken as final: the client dials again.
      {:ok, {:refused, :replaced}} ->
        refuse(t, {:refused_before_proof, :replaced})

      {:ok, {:refused, reason}} ->
        refuse(t, {:refused, reason})
    end
  end

  # The other side's hello: decoded, then checked to be a map of plain
  # data.
  defp open(bytes) do
    with {:ok, hello} <- Codec.decode(bytes),
         :ok <- Codec.hello(hello),
         do: {:ok, hello}
  end

  defp recv_or_close(t, timeout), do: Transport.recv(t, timeout) |> close_on_error(t)
  defp decode_or_close(t, frame), do: Codec.decode(frame) |> close_on_error(t)

  defp close_on_error({:error, _} = error, t) do
    Transport.close(t)
    error
  end

  defp close_on_error(ok, _t), do: ok

  defp refuse_on_error({:error, reason}, t), do: refuse(t, reason)
  defp refuse_on_error(ok, _t), do: ok

  defp refuse(t, reason) do
    Transport.close(t)
    {:error, reason}
  end

  # ---- the server ----

  @doc """
  The server's side, on a transport accepted and ready for the handshake:
  reads the client's hello, picks the highest version both speak,
  welcomes it under this side's proof, and checks the client's proof
  before decoding anything else of its. Then `callbacks.authenticate` with
  the client's hello, and `callbacks.admit` with the id it gave and the
  client's instance (is this a run the listener has replaced?), and last
  `:ready`. Nothing is registered here: what it gives carries the
  client's `instance`, for the peer to register with once the client has
  said `:here`. Reads within 5 s a step.

  Sends no refusal itself: `{:refuse, frame, reason}` is the frame to
  send the client (`{:refused, reason}`, or `{:refused, :replaced, proof}`
  for a run the listener has replaced) and the reason to tell
  `:telemetry`. `{:error, _}` is a failure to send nothing for. The
  transport is left open either way, for the caller to refuse and close.
  """
  @spec server(Transport.t(), keyword() | struct(), map(), callbacks()) ::
          {:ok,
           %{
             version: version(),
             their_hello: map(),
             id: term(),
             instance: binary(),
             assigns: map(),
             transcript: transcript(),
             window: window(),
             secret: non_neg_integer()
           }}
          | {:refuse, tuple(), atom()}
          | {:error, term()}
  def server(t, opts, hello, callbacks) do
    secret = hd(secrets(opts))
    versions = Options.get(opts, :versions)

    result =
      with {:ok, frame} <- Transport.recv(t, @hello_ms),
           {:ok, name, their_versions, nonce} <- first(frame, Options.get(opts, :protocol)),
           {:ok, version} <- highest(versions, their_versions) |> or_no_common_version(),
           mine = Codec.encode(hello),
           server_nonce = :crypto.strong_rand_bytes(32),
           transcript =
             transcript(t, name, their_versions, versions, version, nonce, server_nonce),
           welcome =
             {:welcome, version, pack(versions), mine, server_nonce,
              mac(secret, :server, transcript, mine)},
           :ok <- Transport.send(t, Codec.encode(welcome)),
           {:ok, frame} <- Transport.recv(t, @hello_ms),
           {:ok, {:proof, mac, theirs}} <- proof(frame),
           :ok <- proven(secret, :client, transcript, theirs, mac),
           {:ok, {their, instance, window}} <- opened(theirs),
           :ok <- Codec.hello(their),
           {:ok, id, assigns} <- callbacks.authenticate.(their),
           :ok <-
             callbacks.admit.(id, instance)
             |> replaced_with_proof(secret, transcript),
           mine = Codec.encode(window(opts)),
           ready = {:ready, mine, mac(secret, :ready, transcript, mine)},
           :ok <- Transport.send(t, Codec.encode(ready)) do
        {:ok,
         %{
           version: version,
           their_hello: their,
           id: id,
           instance: instance,
           assigns: assigns,
           transcript: transcript,
           window: window,
           secret: 0
         }}
      end

    case result do
      {:ok, _} = ok ->
        ok

      {:error, {:replaced_with_proof, mac}} ->
        {:refuse, {:refused, :replaced, mac}, :replaced}

      {:error, reason} when is_atom(reason) ->
        {:refuse, {:refused, reason}, reason}

      other ->
        {:error, other}
    end
  end

  defp or_no_common_version({:ok, version}), do: {:ok, version}
  defp or_no_common_version(:error), do: {:error, :no_common_version}

  # A run turned away as replaced is told so under a proof over this
  # handshake: it will stop for good, and must know who said so.
  defp replaced_with_proof({:error, :replaced}, secret, transcript),
    do: {:error, {:replaced_with_proof, mac(secret, :refused, transcript, "replaced")}}

  defp replaced_with_proof(other, _secret, _transcript), do: other

  # The client's proof, read as bytes; anything else is as good as a
  # wrong proof.
  defp proof(frame) do
    case Frame.read(frame, [{:atom, :proof}, {:mac, 64}, {:binary, 0, @any}]) do
      {:ok, proof} -> {:ok, proof}
      :error -> {:error, :not_allowed}
    end
  end

  # The client's first frame, read as bytes (see Hermetic.Frame).
  defp first(<<131, 80, _::binary>>, _name), do: {:error, :compressed}

  defp first(frame, name) do
    hello = [
      {:atom, :hello},
      :int,
      {:binary, 1, @max_name},
      {:binary, 4, 4 * @max_versions},
      {:binary, 32, 32}
    ]

    case Frame.read(frame, hello) do
      {:ok, {:hello, @revision, ^name, versions, nonce}} ->
        case unpack(versions) do
          {:ok, versions} -> {:ok, name, versions, nonce}
          :error -> {:error, :not_a_hello}
        end

      {:ok, {:hello, @revision, _other, _versions, _nonce}} ->
        {:error, :wrong_protocol}

      {:ok, {:hello, _revision, _name, _versions, _nonce}} ->
        {:error, :handshake}

      :error ->
        # Another revision's hello has another shape: told :handshake by
        # its first two fields alone, whatever follows them.
        case revision(frame) do
          {:ok, revision} when revision != @revision -> {:error, :handshake}
          _ -> {:error, :not_a_hello}
        end
    end
  end

  # The revision a hello says, of any revision's shape: a tuple of up to
  # eight that starts {:hello, revision, ...}, as every one so far has.
  defp revision(frame) do
    Enum.find_value(2..8, :error, fn arity ->
      case Frame.head(frame, arity, [{:atom, :hello}, :int]) do
        {:ok, [:hello, revision]} -> {:ok, revision}
        :error -> nil
      end
    end)
  end

  # What a proven client sent with its proof: its hello, its instance and
  # its window.
  defp opened(bytes) do
    case Codec.decode(bytes) do
      {:ok, {hello, instance, window}}
      when is_binary(instance) and byte_size(instance) <= 32 and window?(window) ->
        {:ok, {hello, instance, window}}

      {:ok, _} ->
        {:error, :bad_hello}

      error ->
        error
    end
  end

  # ---- after the handshake ----

  @doc """
  The frame a server sends on a live connection whose identity another
  connection took: `{:replaced, proof}`, the proof over this connection's
  transcript.
  """
  @spec replaced_frame(binary() | nil, transcript()) :: {:replaced, binary() | nil}
  def replaced_frame(secret, transcript), do: {:replaced, mac(secret, :replaced, transcript, "")}

  @doc """
  Whether `mac`, from a live `{:replaced, mac}`, is the server's proof
  over this connection's transcript. Always true without a secret.
  """
  @spec replaced?(binary() | nil, transcript(), term()) :: boolean()
  def replaced?(secret, transcript, mac),
    do: proven(secret, :replaced, transcript, "", mac) == :ok

  # ---- proofs ----

  # What both proofs cover: the handshake's revision, the protocol's
  # name, the versions each side said it speaks and the one picked, both
  # nonces, and, over TLS, the TLS session itself. The revision, so a
  # proof made under one is no use under another. The versions and the
  # pick, so no one between the two can make them speak an older version
  # than the newest both know. Each side's proof also covers what it sends
  # with it (its hello, and its window). So a proof can't be replayed into
  # another handshake, and over TLS a proof made on one connection is no
  # use on another.
  defp transcript(
         t,
         name,
         client_versions,
         server_versions,
         version,
         client_nonce,
         server_nonce
       ) do
    Canonical.encode(
      {@revision, name, client_versions, server_versions, version, client_nonce, server_nonce,
       Transport.binding(t)}
    )
  end

  defp mac(nil, _side, _transcript, _hello), do: nil

  defp mac(secret, side, transcript, hello) do
    :crypto.mac(:hmac, :sha256, secret, [
      "hermetic ",
      Atom.to_string(side),
      0,
      <<byte_size(transcript)::32>>,
      transcript,
      hello
    ])
  end

  @doc """
  Whether `secret` is what `secret:` takes: none, 32 bytes or more, or a
  list of those with at least one. Never a list with a nil in it: a nil
  first would make a server prove nothing and take anyone.
  """
  @spec secrets?(term()) :: boolean()
  def secrets?(nil), do: true
  def secrets?([_ | _] = secrets), do: Enum.all?(secrets, &secret?/1)
  def secrets?(secret), do: secret?(secret)

  defp secret?(secret), do: is_binary(secret) and byte_size(secret) >= 32

  @doc "The secrets `secret:` gives, the current one first; `[nil]` for none."
  @spec secrets(keyword() | struct()) :: [binary() | nil, ...]
  def secrets(opts) do
    case Options.get(opts, :secret) do
      [_ | _] = secrets -> secrets
      secret -> [secret]
    end
  end

  # Which of this client's secrets the server's welcome was proven with,
  # by its place in the list: the secret itself never leaves the process
  # that holds the options (a message can be printed in a crash report).
  defp held(secrets, transcript, theirs, mac) do
    case Enum.find_index(secrets, &(proven(&1, :server, transcript, theirs, mac) == :ok)) do
      nil -> {:error, :server_not_proven}
      which -> {:ok, which}
    end
  end

  # Checked over the bytes as they came, before they are decoded: someone
  # without the secret can't make this side decode anything of theirs.
  defp proven(nil, _side, _transcript, _hello, _mac), do: :ok

  defp proven(secret, side, transcript, hello, mac) do
    if is_binary(mac) and byte_size(mac) == 32 and
         :crypto.hash_equals(mac, mac(secret, side, transcript, hello)),
       do: :ok,
       else: {:error, if(side == :client, do: :not_allowed, else: :server_not_proven)}
  end
end
