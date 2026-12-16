defmodule Hermetic.Round3.Holder do
  @moduledoc false
  # The listener's side of the protocol "round3_hold".
  @behaviour Hermetic.Handler

  # Tells the test it is running, then waits to be told to answer. With
  # `trap: true` in the assigns it traps exits first, as a handler that
  # cleans up after itself might.
  @impl true
  def handle_call(:hold, peer) do
    if peer.assigns[:trap], do: Process.flag(:trap_exit, true)
    send(peer.assigns.test, {:holding, self()})

    receive do
      :answer -> :done
    end
  end

  # Ends itself with reason :normal, an exit signal no try/catch sees.
  def handle_call(:vanish, peer) do
    send(peer.assigns.test, {:vanishing, self()})
    Process.exit(self(), :normal)
    :done
  end

  @impl true
  def handle_cast({:note, text}, peer) when is_binary(text) and byte_size(text) <= 16,
    do: send(peer.assigns.test, {:note, text})
end

defmodule Hermetic.Round3HandshakeTest do
  @moduledoc """
  Round 3 review of the round 2 changes (at bdc89da): the handshake read
  as bytes (Hermetic.Frame), TLS pinned to 1.3, socket: options, handlers
  linked and killed with their connection, and the listener sealing its
  secret.

  Eight of these failed against bdc89da; each says the scenario, the
  impact, a severity and the fix, and now holds it. The rest are attacks
  that failed, kept so they stay failed.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties
  import ExUnit.CaptureLog

  alias Hermetic.{Frame, Transport}
  alias Hermetic.Round3.Holder
  alias Hermetic.Test.ServerHandler

  # Printable, so it shows in a log or an inspect however it's printed.
  @secret "round3-secret-0123456789-abcdefghijklmnop"
  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)
  @tls Path.expand("support/tls", __DIR__)
  @any 0xFFFFFFFF

  # The shapes handshake.ex reads with Frame.
  @hello [
    {:atom, :hello},
    {:binary, 4, 32},
    {:binary, 1, 255},
    {:binary, 4, 128},
    {:binary, 4, 4},
    {:binary, 32, 32}
  ]
  @welcome [
    {:atom, :welcome},
    :int,
    {:binary, 4, 32},
    :int,
    {:binary, 4, 128},
    {:binary, 4, 4},
    {:binary, 0, @any},
    {:binary, 32, 32},
    {:mac, 64}
  ]
  @proof [{:atom, :proof}, {:mac, 64}, {:binary, 0, @any}]
  @refused [{:atom, :refused}, :atom]

  defp listen(opts) do
    defaults = [protocol: "demo", handler: ServerHandler, transport: :tcp, anyone: true, port: 0]

    listener =
      start_supervised!({Hermetic.Listener, Keyword.merge(defaults ++ @fast_listener, opts)},
        id: make_ref()
      )

    {listener, Hermetic.address(listener)}
  end

  defp dial(port, opts) do
    defaults = [protocol: "demo", transport: :tcp, anyone: true, host: "127.0.0.1", port: port]
    start_supervised!({Hermetic.Peer, Keyword.merge(defaults ++ @fast, opts)}, id: make_ref())
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp safe(frame) do
    {:ok, :erlang.binary_to_term(frame, [:safe])}
  rescue
    ArgumentError -> :error
  end

  # ---- an encoder by hand, for each legal external-term-format tag ----

  defp enc(tuple, how) when is_tuple(tuple) do
    items = Tuple.to_list(tuple)
    IO.iodata_to_binary([131, 104, length(items) | Enum.map(items, &item(&1, how))])
  end

  defp item(atom, how) when is_atom(atom), do: atom(Atom.to_string(atom), how.atom)
  defp item(n, how) when is_integer(n), do: int(n, how.int)
  defp item(b, _how) when is_binary(b), do: <<109, byte_size(b)::32, b::binary>>

  defp atom(name, 119), do: <<119, byte_size(name), name::binary>>
  defp atom(name, 118), do: <<118, byte_size(name)::16, name::binary>>
  defp atom(name, 115), do: <<115, byte_size(name), name::binary>>
  defp atom(name, 100), do: <<100, byte_size(name)::16, name::binary>>

  defp int(n, :small) when n in 0..255, do: <<97, n>>
  defp int(n, _), do: <<98, n::signed-32>>

  defp hello_term do
    gen all(
          name <- binary(min_length: 1, max_length: 40),
          versions <- binary(min_length: 4, max_length: 128),
          nonce <- binary(length: 32),
          revisions <- binary(min_length: 4, max_length: 32),
          frame <- binary(length: 4)
        ) do
      {:hello, revisions, name, versions, frame, nonce}
    end
  end

  defp welcome_term do
    gen all(
          revision <- one_of([constant(5), integer(-2_147_483_648..2_147_483_647)]),
          revisions <- binary(min_length: 4, max_length: 32),
          version <- integer(-2_147_483_648..2_147_483_647),
          versions <- binary(min_length: 4, max_length: 128),
          frame <- binary(length: 4),
          hello <- binary(max_length: 200),
          nonce <- binary(length: 32),
          mac <- one_of([constant(nil), binary(max_length: 64)])
        ) do
      {:welcome, revision, revisions, version, versions, frame, hello, nonce, mac}
    end
  end

  defp proof_term do
    gen all(
          mac <- one_of([constant(nil), binary(length: 32), binary(max_length: 64)]),
          bytes <- binary(max_length: 200)
        ) do
      {:proof, mac, bytes}
    end
  end

  defp shaped do
    one_of([
      map(hello_term(), &{&1, @hello}),
      map(welcome_term(), &{&1, @welcome}),
      map(proof_term(), &{&1, @proof})
    ])
  end

  # Every way a peer could encode the same term.
  defp encodings(term) do
    by_hand =
      for atom <- [119, 118, 115, 100],
          int <- [:small, :int],
          do: enc(term, %{atom: atom, int: int})

    by_otp =
      for opts <- [
            [],
            [:deterministic],
            [minor_version: 0],
            [minor_version: 1],
            [minor_version: 2]
          ],
          do: :erlang.term_to_binary(term, opts)

    by_hand ++ by_otp
  end

  # A frame changed the ways an attacker would: a byte flipped, cut short,
  # bytes inserted, bytes added at the end, a length field set huge.
  defp mutate(frame) do
    gen all(
          op <- member_of([:flip, :cut, :insert, :append, :huge, :tag]),
          at <- integer(0..max(byte_size(frame) - 1, 0)),
          byte <- integer(0..255),
          extra <- binary(min_length: 1, max_length: 8)
        ) do
      size = byte_size(frame)
      <<head::binary-size(^at), rest::binary>> = frame

      case {op, rest} do
        {:flip, <<_, tail::binary>>} ->
          head <> <<byte>> <> tail

        {:cut, _} ->
          head

        {:insert, _} ->
          head <> extra <> rest

        {:append, _} ->
          frame <> extra

        {:huge, <<_, _, _, _, tail::binary>>} ->
          head <> <<0xFF, 0xFF, 0xFF, byte>> <> tail

        {:tag, <<_, tail::binary>>} ->
          head <>
            <<Enum.random([97, 98, 100, 104, 105, 109, 110, 115, 118, 119, 77, 80])>> <> tail

        _ ->
          binary_part(frame, 0, size)
      end
    end
  end

  # ==================================================================
  # 1. Hermetic.Frame against binary_to_term(_, [:safe])
  # ==================================================================

  describe "Frame: differential against binary_to_term" do
    property "every legitimate encoding of a hello, welcome or proof reads as binary_to_term does" do
      check all({term, fields} <- shaped(), max_runs: 300) do
        for frame <- encodings(term) do
          assert {:ok, ^term} = safe(frame)
          assert {:ok, ^term} = Frame.read(frame, fields), "refused #{inspect(frame)}"
        end
      end
    end

    property "a frame Frame accepts is a frame binary_to_term reads the same; nothing raises" do
      check all(
              {term, fields} <- shaped(),
              encoding <- member_of(encodings(term)),
              frame <- mutate(encoding),
              max_runs: 3_000
            ) do
        result =
          try do
            Frame.read(frame, fields)
          rescue
            error -> flunk("Frame.read raised #{inspect(error)} on #{inspect(frame)}")
          end

        Frame.head(frame, 5, [{:atom, :hello}, :int])
        for arity <- 2..16, do: Frame.head(frame, arity, [{:atom, :hello}, {:binary, 4, 32}])

        case result do
          {:ok, tuple} ->
            assert {:ok, ^tuple} = safe(frame),
                   "Frame read #{inspect(tuple)}; binary_to_term: #{inspect(safe(frame))}"

          :error ->
            :ok
        end
      end
    end

    test "reading atoms that don't exist makes none" do
      frames =
        for i <- 1..2_000, tag <- [119, 118, 115, 100] do
          <<131, 104, 2>> <> atom("refused", 119) <> atom("r3_never_#{i}_#{tag}", tag)
        end

      Frame.read(hd(frames), @refused)
      before = :erlang.system_info(:atom_count)
      for frame <- frames, do: assert(:error = Frame.read(frame, @refused))
      assert :erlang.system_info(:atom_count) == before
    end

    test "trailing bytes, huge lengths, wrong arities and unknown tags are refused, not raised" do
      nonce = :binary.copy(<<7>>, 32)

      good =
        :erlang.term_to_binary({:hello, <<5::32>>, "demo", <<1::32>>, <<1_048_576::32>>, nonce})

      for frame <- [
            good <> <<0>>,
            good <> :erlang.term_to_binary(:x),
            <<131, 104, 5, 119, 5, "hello", 97, 2, 109, 0xFFFFFFFF::32, "demo">>,
            <<131, 104, 2, 119, 7, "refused", 118, 0xFFFF::16, "x">>,
            <<131, 104, 2, 119, 7, "refused", 118, 300::16, :binary.copy("a", 300)::binary>>,
            <<131, 104, 2, 119, 7, "refused", 119, 3, 0xFF, 0xFE, 0x41>>,
            <<131, 105, 5::32>> <> binary_part(good, 3, byte_size(good) - 3),
            <<131, 104, 4>> <> binary_part(good, 3, byte_size(good) - 3),
            <<131, 104, 255>>,
            <<131>>,
            <<>>,
            <<131, 80, 0, 0, 0, 10, 120, 156>>
          ],
          fields <- [@hello, @welcome, @proof, @refused] do
        assert :error = Frame.read(frame, fields)
        Frame.head(frame, 5, [{:atom, :hello}, :int])
        for arity <- 2..16, do: Frame.head(frame, arity, [{:atom, :hello}, {:binary, 4, 32}])
      end
    end

    # Scenario: a fake server answers the client's first frame with
    # {:refused, atom} where the atom is ATOM_EXT (tag 100, latin-1) holding
    # the bytes C3 A9. binary_to_term reads that as the latin-1 atom :"Ã©"
    # (and with [:safe] refuses it if that atom doesn't exist); Frame reads
    # the bytes as UTF-8 and gives :é. Likewise a latin-1 atom with a byte
    # over 127 that binary_to_term reads fine is refused by Frame.
    # Impact: Frame and binary_to_term disagree on which atom a frame
    # names, so the "read as bytes" parser is not the same language as the
    # decoder it replaced. Today only the client's {:refused, reason} uses a
    # free :atom field, so the reason it reports can differ from what was
    # sent; any future :atom field inherits the bug.
    # Severity: low.
    # Fix: in Frame.atom/1, convert tags 115 and 100 from latin-1
    # (:unicode.characters_to_binary(name, :latin1)) before comparing or
    # looking the atom up, or refuse non-ASCII bytes in those tags.
    test "a latin-1 atom is read as the atom binary_to_term reads" do
      _ = :é
      _ = :"Ã©"
      frame = <<131, 104, 2>> <> atom("refused", 119) <> <<100, 2::16, 0xC3, 0xA9>>

      assert safe(frame) == {:ok, {:refused, :"Ã©"}}
      assert Frame.read(frame, @refused) == safe(frame)
    end
  end

  # ==================================================================
  # 1b. The handshake, end to end, as a stranger
  # ==================================================================

  describe "the server's first read, from a stranger" do
    setup do
      {_listener, port} = listen(secret: @secret)
      %{port: port}
    end

    defp answer(port, frame) do
      {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, packet: 4, active: false])
      :ok = :gen_tcp.send(s, frame)

      result =
        case :gen_tcp.recv(s, 0, 1_000) do
          {:ok, bytes} -> safe(bytes)
          {:error, reason} -> {:closed, reason}
        end

      :gen_tcp.close(s)
      result
    end

    test "a hello in every legitimate encoding is welcomed", %{port: port} do
      nonce = :crypto.strong_rand_bytes(32)
      hello = {:hello, <<5::32>>, "demo", <<1::32, 2::32>>, <<1_048_576::32>>, nonce}

      for frame <- encodings(hello) do
        assert {:ok, {:welcome, 5, <<5::32>>, 1, <<1::32>>, <<1_048_576::32>>, _, _, mac}} =
                 answer(port, frame),
               inspect(frame)

        assert byte_size(mac) == 32
      end
    end

    test "garbage is told only :not_a_hello, :handshake, :wrong_protocol, :no_common_version or :compressed, and nothing raises",
         %{port: port} do
      nonce = :crypto.strong_rand_bytes(32)
      one = <<1::32>>
      good = :erlang.term_to_binary({:hello, <<5::32>>, "demo", one, <<1_048_576::32>>, nonce})

      frames = [
        good <> <<0>>,
        :erlang.term_to_binary({:hello, -1, "demo", one, nonce}),
        :erlang.term_to_binary({:hello, 2 ** 40, "demo", one, nonce}),
        :erlang.term_to_binary({:hello, <<5::32>>, :demo, one, <<1_048_576::32>>, nonce}),
        :erlang.term_to_binary({:hello, <<5::32>>, "other", one, <<1_048_576::32>>, nonce}),
        :erlang.term_to_binary({:hello, <<5::32>>, "", one, <<1_048_576::32>>, nonce}),
        :erlang.term_to_binary(
          {:hello, <<5::32>>, String.duplicate("d", 256), one, <<1_048_576::32>>, nonce}
        ),
        :erlang.term_to_binary({:hello, <<5::32>>, "demo", one, <<1_048_576::32>>, "short"}),
        # Versions that are no list of versions: none, not whole, a zero,
        # not ascending, said twice, too many, and one no integer holds.
        :erlang.term_to_binary({:hello, <<5::32>>, "demo", <<>>, <<1_048_576::32>>, nonce}),
        :erlang.term_to_binary(
          {:hello, <<5::32>>, "demo", <<1::32, 2>>, <<1_048_576::32>>, nonce}
        ),
        :erlang.term_to_binary({:hello, <<5::32>>, "demo", <<0::32>>, <<1_048_576::32>>, nonce}),
        :erlang.term_to_binary(
          {:hello, <<5::32>>, "demo", <<2::32, 1::32>>, <<1_048_576::32>>, nonce}
        ),
        :erlang.term_to_binary(
          {:hello, <<5::32>>, "demo", <<1::32, 1::32>>, <<1_048_576::32>>, nonce}
        ),
        :erlang.term_to_binary(
          {:hello, <<5::32>>, "demo", for(v <- 1..33, into: <<>>, do: <<v::32>>),
           <<1_048_576::32>>, nonce}
        ),
        :erlang.term_to_binary(
          {:hello, <<5::32>>, "demo", <<0xFFFFFFFF::32>>, <<1_048_576::32>>, nonce}
        ),
        :erlang.term_to_binary({:hello, <<5::32>>, "demo", [1], <<1_048_576::32>>, nonce}),
        # None this server speaks.
        :erlang.term_to_binary(
          {:hello, <<5::32>>, "demo", <<7::32, 9::32>>, <<1_048_576::32>>, nonce}
        ),
        # Revision 4's hello: a contract's name and fingerprint.
        :erlang.term_to_binary({:hello, 4, "demo", :crypto.strong_rand_bytes(16), nonce}),
        :erlang.term_to_binary(
          {:hello, <<5::32>>, [1, 2, 3], self(), <<1_048_576::32>>, make_ref()}
        ),
        :erlang.term_to_binary(
          {:hello, <<5::32>>, String.duplicate("demo", 500), one, <<1_048_576::32>>, nonce},
          compressed: 9
        ),
        <<131, 104, 5, 119, 5, "hello", 97, 2, 109, 0xFFFFFFFF::32>>,
        <<131, 104, 5, 100, 5::16, "hello", 98, -7::signed-32, 106, 106, 106>>,
        <<131, 104, 5, 119, 5, "hellp", 97, 2>>,
        <<131, 104, 1, 119, 20, "r3_no_such_atom_xyzz">>,
        <<131>>,
        <<1, 2, 3>>,
        <<>>
      ]

      log =
        capture_log(fn ->
          reasons =
            for frame <- frames do
              case answer(port, frame) do
                {:ok, {:refused, reason}} -> reason
                {:ok, {:refused, :no_common_version, _versions}} -> :no_common_version
                {:closed, _} -> :closed
                other -> flunk("#{inspect(frame)} got #{inspect(other)}")
              end
            end

          send(self(), {:reasons, reasons})
          Process.sleep(100)
        end)

      assert_received {:reasons, reasons}

      assert Enum.uniq(reasons) --
               [
                 :not_a_hello,
                 :handshake,
                 :wrong_protocol,
                 :no_common_version,
                 :compressed,
                 :closed
               ] ==
               [],
             inspect(reasons)

      # Before round 2 a frame that wasn't a term was told :not_a_term;
      # now it's :not_a_hello, which says no more.
      refute :not_a_term in reasons
      # Each kind of refusal was reached.
      for reason <- [:not_a_hello, :handshake, :wrong_protocol, :no_common_version, :compressed],
          do: assert(reason in reasons, "#{reason} not among #{inspect(reasons)}")

      refute log =~ "terminating"
      refute log =~ "** ("
    end

    # Scenario: a stranger sends a good hello, gets a welcome, then sends a
    # second frame that isn't {:proof, mac, bytes} as bytes (a list, a
    # pid, garbage). Before round 2 a frame that wasn't a term was refused
    # (:not_a_term) and counted in [:hermetic, :refused]; now Frame.read
    # gives :error, which falls through `with` to the catch-all and the
    # connection is closed with no telemetry at all.
    # Impact: an operator watching [:hermetic, :refused] for probing sees
    # the first step but never a malformed second one; "a refused hello
    # goes only to :telemetry" isn't true for a refused proof.
    # Severity: low.
    # Fix: in Peer.welcome/1, map Frame.read's :error to
    # {:error, :not_allowed} (the same answer as a wrong proof, so it tells
    # the stranger nothing new).
    test "a malformed proof is counted in telemetry like any refused hello", %{port: port} do
      test = self()
      id = make_ref()

      :telemetry.attach(
        id,
        [:hermetic, :refused],
        fn _, _, meta, _ -> send(test, {:refused, meta.what, meta.reason}) end,
        nil
      )

      try do
        {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, packet: 4, active: false])

        hello =
          {:hello, <<5::32>>, "demo", <<1::32>>, <<1_048_576::32>>, :crypto.strong_rand_bytes(32)}

        :ok = :gen_tcp.send(s, :erlang.term_to_binary(hello))
        {:ok, _welcome} = :gen_tcp.recv(s, 0, 1_000)
        :ok = :gen_tcp.send(s, :erlang.term_to_binary([:proof, "not", "a", "tuple"]))
        :gen_tcp.recv(s, 0, 1_000)
        assert_receive {:refused, :hello, _reason}, 1_000
      after
        :telemetry.detach(id)
      end
    end
  end

  describe "the client's read of a welcome, from a fake server" do
    defp fake_answer(frame) do
      {:ok, fake} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(fake)

      log =
        capture_log(fn ->
          client = dial(port, secret: @secret, hello: %{id: "c1"})
          {:ok, s} = :gen_tcp.accept(fake, 2_000)
          {:ok, _first} = :gen_tcp.recv(s, 0, 2_000)
          :ok = :gen_tcp.send(s, frame)
          # The client hangs up; it sends nothing of its own.
          assert {:error, :closed} = :gen_tcp.recv(s, 0, 2_000)
          send(self(), {:status, Hermetic.Test.Peers.info(client).status, Process.alive?(client)})
        end)

      :gen_tcp.close(fake)
      assert_received {:status, :down, true}
      log
    end

    test "refused reasons and welcomes no binary_to_term would read are refused without a crash" do
      long = :binary.copy("a", 300)

      for frame <- [
            <<131, 104, 2, 119, 7, "refused", 118, 300::16, long::binary>>,
            <<131, 104, 2, 119, 7, "refused", 119, 3, 0xFF, 0xFE, 0x41>>,
            <<131, 104, 2, 119, 7, "refused", 100, 1::16, 0xE9>>,
            <<131, 104, 2, 119, 7, "refused", 119, 20, "r3_no_such_atom_abcd">>,
            :erlang.term_to_binary({:refused, :not_allowed}) <> <<0>>,
            :erlang.term_to_binary(
              {:welcome, 5, <<5::32>>, 1, <<1::32>>, <<1_048_576::32>>, "h",
               :binary.copy(<<1>>, 32), nil},
              compressed: 9
            ),
            # Revision 4's welcome, and versions that are none.
            :erlang.term_to_binary({:welcome, "p", "h", :binary.copy(<<1>>, 32), nil}),
            :erlang.term_to_binary(
              {:welcome, 5, <<5::32>>, 1, <<0::32>>, <<1_048_576::32>>, "h",
               :binary.copy(<<1>>, 32), nil}
            ),
            :erlang.term_to_binary(
              {:welcome, 5, <<5::32>>, 1, <<1, 2, 3>>, <<1_048_576::32>>, "h",
               :binary.copy(<<1>>, 32), nil}
            ),
            <<131, 104, 6, 119, 7, "welcome", 109, 0xFFFFFFFF::32>>
          ] do
        log = fake_answer(frame)
        refute log =~ "** (", "#{inspect(frame)}: #{log}"
        refute log =~ "terminating"
      end
    end
  end

  # ==================================================================
  # 2. TLS 1.3, pinned
  # ==================================================================

  describe "TLS 1.3 pin" do
    @server_tls [certfile: ~c"#{@tls}/cert.pem", keyfile: ~c"#{@tls}/key.pem"]

    # Scenario: socket: [versions: [:"tlsv1.3"], versions: [:"tlsv1.2"]].
    # Transport.socket!/3 looks only at the first versions: (Keyword.get);
    # OTP's :ssl takes the last one. So the start-time check passes, and
    # the listener (or client) negotiates a TLS 1.2 session; only the
    # check after the handshake (tls13/1) closes it.
    # Impact: the pin the docs describe ("TLS 1.3 only"; "a client asking
    # for TLS 1.2 is refused at start, with a reason") is only enforced
    # after a full TLS 1.2 handshake with a stranger; a configuration
    # mistake that should fail at start instead fails every connection.
    # Severity: low (tls13/1 still holds; see the next two tests).
    # Fix: in socket!/3, refuse if Keyword.get_values(socket, :versions)
    # is anything but [] or [[:"tlsv1.3"]]; or drop versions: from
    # socket_opts before appending tls/1's.
    test "a second versions: in socket: is refused at start" do
      sneaky = [verify: :verify_none, versions: [:"tlsv1.3"], versions: [:"tlsv1.2"]]

      assert_raise ArgumentError, ~r/TLS 1.3 only/, fn ->
        Transport.private!(:tls, "example.com", [socket: sneaky], :client)
      end
    end

    # These two once reached the TLS 1.2 session itself, where tls13/1
    # closed it. Since round 3 the second versions: is refused at start,
    # before any socket: the runtime check stays behind it.
    test "a listener given a second versions: doesn't start" do
      sneaky = @server_tls ++ [versions: [:"tlsv1.3"], versions: [:"tlsv1.2", :"tlsv1.3"]]
      Process.flag(:trap_exit, true)

      {result, _log} =
        with_log(fn ->
          Hermetic.Test.Listening.start(
            [protocol: "demo", handler: ServerHandler, port: 0, transport: :tls, socket: sneaky] ++
              [secret: @secret]
          )
        end)

      assert {:error, {%ArgumentError{message: "Hermetic speaks TLS 1.3 only" <> _}, _}} = result
    end

    test "a client given a second versions: doesn't start" do
      sneaky = [verify: :verify_none, versions: [:"tlsv1.3"], versions: [:"tlsv1.2"]]

      {result, _log} =
        with_log(fn ->
          GenServer.start(Hermetic.Peer,
            protocol: "demo",
            host: "127.0.0.1",
            port: 1,
            transport: :tls,
            socket: sneaky,
            secret: @secret
          )
        end)

      assert {:error, {%ArgumentError{message: "Hermetic speaks TLS 1.3 only" <> _}, _}} = result
    end
  end

  # ==================================================================
  # 3. socket: options that would get around the plaintext or 0700 rules
  # ==================================================================

  describe "socket: options" do
    test "fd: of a socket bound to every address can't widen a plain TCP listener" do
      Process.flag(:trap_exit, true)
      {:ok, wide} = :gen_tcp.listen(0, ip: {0, 0, 0, 0})
      {:ok, fd} = :inet.getfd(wide)

      capture_log(fn ->
        send(
          self(),
          {:r,
           Hermetic.listen(
             protocol: "demo",
             handler: ServerHandler,
             transport: :tcp,
             anyone: true,
             port: 0,
             socket: [fd: fd]
           )}
        )
      end)

      assert_received {:r, r}

      case r do
        {:ok, listener} ->
          {:ok, {address, _}} =
            Hermetic.Test.Listening.socket(listener).socket |> :inet.sockname()

          GenServer.stop(listener)
          assert address == {127, 0, 0, 1}

        {:error, _} ->
          :ok
      end

      :gen_tcp.close(wide)
    end

    test "ifaddr: in socket: can't move a :local listener out of its private folder" do
      base = Path.join(System.tmp_dir!(), "r3-#{System.unique_integer([:positive])}")
      private = Path.join(base, "private")
      open = Path.join(base, "open")
      File.mkdir_p!(private)
      File.mkdir_p!(open)
      File.chmod!(private, 0o700)
      File.chmod!(open, 0o777)
      on_exit(fn -> File.rm_rf(base) end)
      Process.flag(:trap_exit, true)

      result =
        Hermetic.listen(
          protocol: "demo",
          handler: ServerHandler,
          transport: :local,
          path: Path.join(private, "s"),
          socket: [ifaddr: {:local, Path.join(open, "s")}]
        )

      case result do
        {:ok, listener} ->
          path = Hermetic.address(listener)
          GenServer.stop(listener)
          assert Path.dirname(path) == private

        {:error, _} ->
          :ok
      end

      # Nothing listens in the open folder.
      assert {:error, _} =
               :gen_tcp.connect({:local, Path.join(open, "s")}, 0, [active: false], 200)
    end
  end

  # ==================================================================
  # 4. Handlers linked and killed with their connection
  # ==================================================================

  describe "handlers" do
    defp hold_pair(assigns \\ %{}) do
      test = self()

      {listener, port} =
        listen(
          protocol: "round3_hold",
          handler: Holder,
          authenticate: fn _ -> {:ok, make_ref(), Map.put(assigns, :test, test)} end
        )

      client = dial(port, protocol: "round3_hold")
      assert eventually(fn -> Hermetic.Test.Peers.info(client).status == :up end)
      [{_id, server}] = Hermetic.Test.Listening.peers(listener)
      {listener, client, server}
    end

    test "a handler that doesn't trap exits goes with a peer killed outright" do
      {_listener, client, server} = hold_pair()
      spawn(fn -> Hermetic.call(client, :hold, 10_000) end)
      assert_receive {:holding, handler}, 1_000

      Process.exit(server, :kill)
      assert eventually(fn -> not Process.alive?(handler) end)
    end

    # Scenario: a call's handler traps exits (it, or a library it calls,
    # sets Process.flag(:trap_exit, true) to clean up). The server peer is
    # killed outright (:brutal_kill, Process.exit(pid, :kill)), so it runs
    # no code; the link delivers {:EXIT, peer, :killed} as a message the
    # handler never reads, and the handler runs on forever.
    # Impact: L4 ("nothing is left behind") and the comment on answer/4
    # ("a peer killed outright ... still takes its handlers with it") fail
    # for any trapping handler: a client can leave one per call each time
    # the server's peers are brutally killed (a supervisor shutdown with
    # :brutal_kill, a Listener crash taking its DynamicSupervisor down).
    # Severity: low.
    # Fix: hard to do from the handler's side alone. Run handlers under
    # the peer's own supervisor (a Task.Supervisor linked to the listener,
    # not the peer) so something that survives the peer kills them, or
    # spawn each handler through a tiny non-trapping proxy that monitors
    # the peer and kills the handler on DOWN.
    test "a handler that traps exits goes with a peer killed outright" do
      {_listener, client, server} = hold_pair(%{trap: true})
      spawn(fn -> Hermetic.call(client, :hold, 10_000) end)
      assert_receive {:holding, handler}, 1_000
      on_exit(fn -> Process.exit(handler, :kill) end)

      Process.exit(server, :kill)
      assert eventually(fn -> not Process.alive?(handler) end), "the handler is still running"
    end

    test "a handler that traps exits is still stopped when its connection ends" do
      {_listener, client, server} = hold_pair(%{trap: true})
      spawn(fn -> Hermetic.call(client, :hold, 10_000) end)
      assert_receive {:holding, handler}, 1_000

      # The connection ends the ordinary way: down/2 kills, which no trap stops.
      send(server, :replaced)
      assert eventually(fn -> not Process.alive?(handler) end)
    end

    test "a handler killed from outside is :raised to its caller, and the connection stays up" do
      {_listener, client, server} = hold_pair()
      test = self()
      id = make_ref()

      :telemetry.attach(
        id,
        [:hermetic, :call, :stop],
        fn _, _, meta, _ -> send(test, {:call_stop, meta.result}) end,
        nil
      )

      try do
        caller = Task.async(fn -> Hermetic.call(client, :hold, 5_000) end)
        assert_receive {:holding, handler}, 1_000

        # The EXIT this sends the peer must not be taken for its inbox's.
        Process.exit(handler, :kill)
        assert {:error, :raised} = Task.await(caller)
        assert_receive {:call_stop, :raised}, 1_000

        assert Process.alive?(server)
        assert Hermetic.Test.Peers.info(client).status == :up
        assert :ok = Hermetic.cast(client, {:note, "still here"})
        assert_receive {:note, "still here"}, 1_000
      after
        :telemetry.detach(id)
      end
    end

    test "an answer in flight when its connection ends is dropped, not sent, and frees its slot" do
      {listener, client, server} = hold_pair()
      caller = Task.async(fn -> Hermetic.call(client, :hold, 5_000) end)
      assert_receive {:holding, handler}, 1_000

      # The answer is queued behind :replaced: the connection ends first.
      :sys.suspend(server)
      send(server, :replaced)
      send(handler, :answer)
      assert eventually(fn -> not Process.alive?(handler) end)
      :sys.resume(server)

      assert {:error, :interrupted} = Task.await(caller)
      assert eventually(fn -> not Process.alive?(server) end)
      assert eventually(fn -> Hermetic.peers(listener) == [] end)
    end

    test "max_calls counts only handlers still running on this connection" do
      test = self()

      {listener, port} =
        listen(
          protocol: "round3_hold",
          handler: Holder,
          max_calls: 1,
          authenticate: fn _ -> {:ok, :same, %{test: test}} end
        )

      client = dial(port, protocol: "round3_hold")
      assert eventually(fn -> Hermetic.Test.Peers.info(client).status == :up end)
      spawn(fn -> Hermetic.call(client, :hold, 10_000) end)
      assert_receive {:holding, first}, 1_000
      assert {:error, {:remote, :busy}} = Hermetic.call(client, :hold, 1_000)

      # The connection ends; its handler goes, and the next one has the slot.
      [{_, server}] = Hermetic.Test.Listening.peers(listener)
      Process.exit(server, :kill)
      assert eventually(fn -> not Process.alive?(first) end)
      assert eventually(fn -> Hermetic.Test.Peers.info(client).status == :up end, 200)

      spawn(fn -> Hermetic.call(client, :hold, 10_000) end)
      assert_receive {:holding, second}, 2_000
      send(second, :answer)
    end

    # Scenario: a handler ends with Process.exit(self(), :normal) (or is
    # sent exit(pid, :normal) by itself via a library). That's an exit
    # signal, not an exception, so answer/4's try/catch never sees it, no
    # {:answer, ...} is sent, and the DOWN arrives with reason :normal,
    # which `handle_info({:DOWN, ...})` treats as "answered" and sends no
    # :fail.
    # Impact: C4 says a handler that fails is an error to its caller at
    # once; this caller waits out its whole timeout (default 5 s, possibly
    # :infinity, which then hangs until the connection ends).
    # Severity: medium (pre-existing, left open by round 2).
    # Fix: in the DOWN clause, send {:fail, ref, :raised} for any handler
    # still in `running`, whatever the reason: a handler that answered has
    # already been removed by the {:answer, ...} clause.
    test "a handler that exits :normal without answering is an error to its caller at once" do
      {_listener, client, _server} = hold_pair()
      started = System.monotonic_time(:millisecond)
      result = Hermetic.call(client, :vanish, 3_000)
      elapsed = System.monotonic_time(:millisecond) - started
      assert_received {:vanishing, _}
      assert {:error, :raised} = result
      assert elapsed < 1_000
    end
  end

  # ==================================================================
  # 5. The secret, kept out of what is printed
  # ==================================================================

  describe "the listener's secret" do
    test "isn't in :sys.get_status of the listener, or of its peers' supervisor" do
      {listener, port} = listen(secret: @secret)
      client = dial(port, secret: @secret)
      assert eventually(fn -> Hermetic.Test.Peers.info(client).status == :up end)

      refute inspect(:sys.get_status(listener), limit: :infinity, printable_limit: :infinity) =~
               @secret

      sup = Hermetic.Test.Listening.peer_sup(listener)

      refute inspect(:sys.get_status(sup), limit: :infinity, printable_limit: :infinity) =~
               @secret

      [{_, server}] = Hermetic.Test.Listening.peers(listener)

      refute inspect(:sys.get_status(server), limit: :infinity, printable_limit: :infinity) =~
               @secret
    end

    test "isn't in the crash report of a listener that crashes" do
      log =
        capture_log(fn ->
          {:ok, listener} =
            Hermetic.listen(
              protocol: "demo",
              handler: ServerHandler,
              transport: :tcp,
              anyone: true,
              port: 0,
              secret: @secret
            )

          Process.unlink(listener)
          ref = Process.monitor(listener)
          send(listener, {:EXIT, self(), :boom})
          assert_receive {:DOWN, ^ref, _, _, :boom}, 1_000
          Process.sleep(100)
        end)

      assert log =~ "boom"
      refute log =~ @secret
    end

    # Scenario: Hermetic.listen/1 (or {Hermetic.Listener, opts} under a
    # supervisor) without contract:, or transport: :local without path:,
    # or transport: :memory without address:. Listener.init/1 calls
    # Peer.check!/1 and Transport.listen/3, which use Keyword.fetch!; the
    # KeyError's message is the whole keyword list, secret included. It is
    # printed in the listener's crash report and returned in {:error, _}.
    # The same holds for a client without host:/port:/path:/address:
    # (Peer.init/1). The round 2 claim "a peer that crashes never shows the
    # secret" is kept by format_status, but not for a raise in init.
    # Impact: the shared secret, the only thing that keeps strangers out,
    # lands in logs and error tracking from a typo in configuration.
    # Severity: medium.
    # Fix: check required options in check!/1 with a message that names
    # the missing key only (Keyword.has_key?/raise ArgumentError), and in
    # Transport use Keyword.get + raise without the list; or drop :secret
    # from opts before anything that can raise and carry it separately.
    # Refused in the caller now (Hermetic.Options): the exception is what
    # the caller is given, so it is what must not show the secret.
    defp refused(start) do
      start.()
    rescue
      error in ArgumentError -> {:error, error}
    end

    test "isn't printed when the listener's options miss a required key" do
      for opts <- [
            [handler: ServerHandler, transport: :tcp, port: 0, secret: @secret],
            [protocol: "demo", handler: ServerHandler, transport: :local, secret: @secret],
            [protocol: "demo", handler: ServerHandler, transport: :memory, secret: @secret]
          ] do
        Process.flag(:trap_exit, true)

        log =
          capture_log(fn ->
            send(self(), {:result, refused(fn -> Hermetic.listen(opts) end)})
            Process.sleep(50)
          end)

        assert_received {:result, {:error, reason}}
        refute log =~ @secret, "logged: #{log}"
        refute inspect(reason, limit: :infinity, printable_limit: :infinity) =~ @secret
      end
    end

    test "isn't printed when a client's options miss a required key (same scenario and fix)" do
      Process.flag(:trap_exit, true)

      log =
        capture_log(fn ->
          send(
            self(),
            {:result,
             refused(fn ->
               Hermetic.connect(protocol: "demo", transport: :tcp, port: 1, secret: @secret)
             end)}
          )

          Process.sleep(50)
        end)

      assert_received {:result, {:error, reason}}
      refute log =~ @secret
      refute inspect(reason, limit: :infinity, printable_limit: :infinity) =~ @secret
    end

    # Scenario: the listener is started the documented way, as a child
    # ({Hermetic.Listener, opts}) of the application's supervisor.
    # Listener.child_spec/1 puts opts, secret included, in the child's
    # start: {Hermetic.Listener, :start_link, [opts]}. :sys.get_status of
    # that supervisor prints it, and so does the supervisor's report when
    # the listener crashes or fails to restart ("Start Call:"), in any
    # app that turns on SASL reports. Round 2 sealed the secret in the
    # listener's own DynamicSupervisor, not in the one above it.
    # Impact: the secret in observer, remote consoles, crash dumps and
    # error trackers that capture supervisor state.
    # Severity: medium (the same holds for {Hermetic.Peer, opts}).
    # Fix: make child_spec/1 seal opts too:
    # start: {Hermetic.Listener, :start_sealed, [fn -> opts end]}, and the
    # same for Peer.child_spec/1.
    # Now (#34): nothing is sealed. A child spec holds the options as
    # given, so a secret kept out of it is given as a function or
    # `{m, f, a}`, called in the init/1 of each process that needs it.
    test "isn't in the child spec its own supervisor holds" do
      {:ok, sup} =
        Supervisor.start_link(
          [
            {Hermetic.Listener,
             [
               protocol: "demo",
               handler: ServerHandler,
               transport: :tcp,
               port: 0,
               secret: fn -> @secret end
             ]}
          ],
          strategy: :one_for_one
        )

      status = inspect(:sys.get_status(sup), limit: :infinity, printable_limit: :infinity)
      Supervisor.stop(sup)
      refute status =~ @secret
    end
  end
end
