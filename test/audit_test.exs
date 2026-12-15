defmodule Hermetic.AuditTest do
  @moduledoc """
  What a read of the whole library found, each as a test that failed
  before its fix.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Hermetic.Test.{Greeting, V1, Wire}

  @tls Path.expand("support/tls", __DIR__)

  defp eventually(fun, tries \\ 150) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  # A server by hand that fills the client's socket: it finishes the
  # handshake and then reads nothing until told to.
  defp deaf_server do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, packet: 4, active: false, reuseaddr: true, recbuf: 4_096])

    {:ok, port} = :inet.port(listen)
    test = self()

    pid =
      spawn_link(fn ->
        {:ok, s} = :gen_tcp.accept(listen)
        :ok = Wire.welcome(s)
        :ok = Wire.send_term(s, Wire.ready())
        send(test, :handshaken)

        receive do
          :read -> :ok
        end

        send(test, {:frames, drain(s, [])})
      end)

    {port, pid}
  end

  defp drain(s, acc) do
    case :gen_tcp.recv(s, 0, 500) do
      {:ok, frame} -> drain(s, [:erlang.binary_to_term(frame) | acc])
      {:error, _} -> Enum.reverse(acc)
    end
  end

  describe "F3: a client comes back by itself" do
    # A server that finishes the handshake and closes at once, over and
    # over, is dialed again each time. (A connector that could not hand
    # its socket over used to end without a word, and the peer would have
    # waited for it forever; nothing here makes a handover fail, so this
    # holds the behaviour, and the connector now always says how it went.)
    test "after a server that closes the moment the handshake is done" do
      {:ok, listen} =
        :ssl.listen(0, [
          :binary,
          packet: 4,
          active: false,
          reuseaddr: true,
          versions: [:"tlsv1.3"],
          certfile: ~c"#{@tls}/cert.pem",
          keyfile: ~c"#{@tls}/key.pem"
        ])

      {:ok, {_, port}} = :ssl.sockname(listen)
      test = self()

      spawn_link(fn -> slam(listen, test) end)

      {:ok, peer} =
        Hermetic.connect(
          contract: V1,
          host: "localhost",
          port: port,
          transport: :tls,
          socket: [verify: :verify_peer, cacertfile: ~c"#{@tls}/ca.pem"],
          backoff_ms: {10, 20},
          heartbeat_ms: 50,
          dead_after_ms: 2_000
        )

      # It keeps dialing: a server that slams the door forty times is
      # dialed a forty-first.
      for n <- 1..40 do
        assert_receive {:slammed, ^n},
                       15_000,
                       "the client stopped dialing after #{n - 1}: #{inspect(:sys.get_state(peer) |> Map.take([:status, :connector, :attempt, :transport]))}"
      end

      GenServer.stop(peer)
    end
  end

  defp until_call(s) do
    case Wire.recv_term(s, 5_000) do
      {:ok, {:call, _, _, _} = call} -> call
      {:ok, _} -> until_call(s)
    end
  end

  # Between a client and the real server, passing the whole handshake
  # through, and then writing :replaced to the client.
  defp inject(listen, real, test, n) do
    {:ok, c} = :gen_tcp.accept(listen)
    {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", real, [:binary, packet: 4, active: false])

    with {:ok, hello} <- :gen_tcp.recv(c, 0, 2_000),
         :ok <- :gen_tcp.send(s, hello),
         {:ok, welcome} <- :gen_tcp.recv(s, 0, 2_000),
         :ok <- :gen_tcp.send(c, welcome),
         {:ok, proof} <- :gen_tcp.recv(c, 0, 2_000),
         :ok <- :gen_tcp.send(s, proof),
         {:ok, ready} <- :gen_tcp.recv(s, 0, 2_000),
         :ok <- :gen_tcp.send(c, ready) do
      frame = if rem(n, 2) == 1, do: :replaced, else: {:replaced, :crypto.strong_rand_bytes(32)}
      :gen_tcp.send(c, :erlang.term_to_binary(frame))
      send(test, {:injected, n})
    end

    Process.sleep(50)
    :gen_tcp.close(c)
    :gen_tcp.close(s)
    inject(listen, real, test, n + 1)
  end

  # Between a client and the real server: the hello and the welcome go
  # through untouched, and then the client is told it was replaced.
  defp meddle(listen, real, test, n) do
    {:ok, c} = :gen_tcp.accept(listen)
    {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", real, [:binary, packet: 4, active: false])

    with {:ok, hello} <- :gen_tcp.recv(c, 0, 2_000),
         :ok <- :gen_tcp.send(s, hello),
         {:ok, welcome} <- :gen_tcp.recv(s, 0, 2_000),
         :ok <- :gen_tcp.send(c, welcome),
         {:ok, _proof} <- :gen_tcp.recv(c, 0, 2_000) do
      for frame <- [{:refused, :replaced}, {:refused, :replaced, :crypto.strong_rand_bytes(32)}],
          rem(n, 2) == rem(if(tuple_size(frame) == 2, do: 1, else: 0), 2),
          do: :gen_tcp.send(c, :erlang.term_to_binary(frame))

      send(test, {:meddled, n})
    end

    :gen_tcp.close(c)
    :gen_tcp.close(s)
    meddle(listen, real, test, n + 1)
  end

  # Finish the handshake, then close at once, again and again.
  defp slam(listen, test, n \\ 1) do
    {:ok, s} = :ssl.transport_accept(listen)

    with {:ok, s} <- :ssl.handshake(s, 2_000),
         {:ok, frame} <- :ssl.recv(s, 0, 2_000),
         {:hello, 4, _name, print, _nonce} = :erlang.binary_to_term(frame),
         welcome =
           {:welcome, print, :erlang.term_to_binary(%{}), :crypto.strong_rand_bytes(32), nil},
         :ok <- :ssl.send(s, :erlang.term_to_binary(welcome)),
         {:ok, _proof} <- :ssl.recv(s, 0, 2_000),
         :ok <- :ssl.send(s, :erlang.term_to_binary(Wire.ready())) do
      :ssl.close(s)
      send(test, {:slammed, n})
    end

    slam(listen, test, n + 1)
  end

  describe "C3: a caller can tell it didn't happen from it might have" do
    # A call that waited in the peer's mailbox past its own timeout, behind
    # a write to a server that had stopped reading, used to be sent when
    # the write let go: asked of the server after its caller had been told
    # {:error, :timeout} and gone. Since writes are a writer process's
    # (handshake revision 3) the peer is never behind a write: a call to a
    # server that has stopped reading finds the send queue full and is
    # told {:error, :busy} at once, and is never sent.
    test "a call whose caller gave up before it was sent is never sent" do
      {port, server} = deaf_server()

      {:ok, peer} =
        Hermetic.connect(
          contract: V1,
          transport: :tcp,
          anyone: true,
          port: port,
          host: "127.0.0.1",
          heartbeat_ms: 5_000,
          dead_after_ms: 20_000,
          max_send_queue_bytes: 1_048_576,
          socket: [sndbuf: 4_096]
        )

      assert_receive :handshaken, 2_000
      assert eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end)

      # Fill the send queue until a cast is turned away, then with ever
      # smaller ones, until there is no room for even a small call.
      for size <- [60_000, 1_000, 0] do
        note = String.duplicate("x", size)

        assert Stream.repeatedly(fn -> Hermetic.cast(peer, {:note, note}) end)
               |> Stream.take(200)
               |> Enum.find(&(&1 != :ok)) == {:error, :busy}
      end

      assert Hermetic.Test.Peers.info(peer).status == :up
      assert {:error, :busy} = Hermetic.call(peer, {:grant, "late.example"}, 100)

      send(server, :read)
      assert_receive {:frames, frames}, 30_000

      refute Enum.any?(frames, &match?({:call, _, {:grant, "late.example"}, _}, &1)),
             "the call was sent after its caller had been told :busy"

      GenServer.stop(peer)
    end

    test "a call cut off in flight is :interrupted; one never sent is :disconnected" do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)
      test = self()

      spawn_link(fn ->
        {:ok, s} = :gen_tcp.accept(listen)
        :ok = Wire.welcome(s)
        :ok = Wire.send_term(s, Wire.ready())
        # The call arrives, and the connection goes with it unanswered.
        {:call, _ref, {:grant, "a.example"}, _left} = until_call(s)
        :gen_tcp.close(s)
        :gen_tcp.close(listen)
        send(test, :cut)
      end)

      {:ok, peer} =
        Hermetic.connect(
          contract: V1,
          transport: :tcp,
          anyone: true,
          port: port,
          host: "127.0.0.1",
          backoff_ms: {2_000, 2_000},
          heartbeat_ms: 100,
          dead_after_ms: 2_000
        )

      assert eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end)

      # Sent, and then the connection ended: it may have run.
      assert {:error, :interrupted} = Hermetic.call(peer, {:grant, "a.example"}, 5_000)
      assert_receive :cut

      # Down when asked: it never left.
      assert {:error, :disconnected} = Hermetic.call(peer, {:grant, "a.example"}, 5_000)

      GenServer.stop(peer)
    end
  end

  describe "a run replaced is remembered while its id is away" do
    # Each time an id's connection went, a timer was set to forget its
    # replaced runs after the grace; the first to fire forgot them even if
    # the id had come back and gone again a moment before.
    test "for the whole grace after it last went, not after it first went" do
      {:ok, listener} =
        Hermetic.listen(contract: V1, transport: :tcp, anyone: true, port: 0)

      # The listener's registrar takes peers' registrations.
      registrar = Hermetic.Test.Listening.registrar(listener)
      reaper = spawn(fn -> Process.sleep(:infinity) end)
      run = fn -> spawn(fn -> Process.sleep(:infinity) end) end

      old = run.()
      assert :ok = GenServer.call(registrar, {:register, "x", old, reaper, "run-a"})

      new = run.()
      assert :ok = GenServer.call(registrar, {:register, "x", new, reaper, "run-b"})

      assert {:error, :replaced} =
               GenServer.call(registrar, {:register, "x", run.(), reaper, "run-a"})

      # run-b drops, comes back, and drops again. The timer set when it
      # first went fires now, said here by hand so no clock is raced: it
      # is not the last going's, and forgets nothing.
      Process.exit(new, :kill)
      assert eventually(fn -> Hermetic.whereis(listener, "x") == nil end)
      again = run.()
      assert :ok = GenServer.call(registrar, {:register, "x", again, reaper, "run-b"})
      Process.exit(again, :kill)
      assert eventually(fn -> Hermetic.whereis(listener, "x") == nil end)

      %{away: %{"x" => last}} = Hermetic.Test.Listening.rules(listener).registry
      send(registrar, {:forget, "x", make_ref()})

      assert {:error, :replaced} =
               GenServer.call(registrar, {:register, "x", run.(), reaper, "run-a"})

      # The last going's does.
      send(registrar, {:forget, "x", last})
      assert :ok = GenServer.call(registrar, {:register, "x", run.(), reaper, "run-a"})

      GenServer.stop(listener)
    end
  end

  describe "broadcast" do
    # Peers were told one after another, so each one too busy to take a
    # cast (stuck writing to a client that had stopped reading) held up
    # every peer after it for five seconds.
    test "peers too busy to take it hold up no one else" do
      {:ok, listener} =
        Hermetic.listen(
          contract: V1,
          transport: :tcp,
          anyone: true,
          router: Hermetic.Test.ServerRouter,
          port: 0,
          authenticate: fn hello -> {:ok, hello.id} end
        )

      port = Hermetic.address(listener)

      clients =
        for id <- ~w(a b c d) do
          {:ok, peer} =
            Hermetic.connect(
              contract: V1,
              transport: :tcp,
              anyone: true,
              router: Hermetic.Test.ClientRouter,
              host: "127.0.0.1",
              port: port,
              hello: %{id: id},
              assigns: %{test: self()}
            )

          peer
        end

      assert eventually(fn -> length(Hermetic.peers(listener)) == 4 end)

      for id <- ~w(a b c), do: :sys.suspend(Hermetic.whereis(listener, id))

      {micros, result} = :timer.tc(fn -> Hermetic.broadcast(listener, {:revoke, "x.example"}) end)

      assert {:ok, 1} = result
      assert_receive {:revoked, "x.example"}, 1_000

      assert micros < 9_000_000,
             "three busy peers took #{div(micros, 1_000)} ms, one after another"

      for id <- ~w(a b c), do: :sys.resume(Hermetic.whereis(listener, id))
      Enum.each(clients, &GenServer.stop/1)
      GenServer.stop(listener)
    end
  end

  describe "S3: no one without the secret stops a client" do
    # Found by the handshake's model (formal/handshake, refusal_authentic).
    # Someone on the path passes the real server's welcome along, and
    # then, in place of :ready, says {:refused, :replaced}. It carried no
    # proof, and the client took it as final: down for good.
    test "a refusal as replaced, passed off after the real welcome, is not believed" do
      secret = :crypto.strong_rand_bytes(32)
      {:ok, listener} = Hermetic.listen(contract: V1, transport: :tcp, port: 0, secret: secret)
      real = Hermetic.address(listener)

      {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)
      test = self()

      spawn_link(fn -> meddle(listen, real, test, 1) end)

      {:ok, peer} =
        Hermetic.connect(
          contract: V1,
          transport: :tcp,
          anyone: true,
          host: "127.0.0.1",
          port: port,
          secret: secret,
          backoff_ms: {10, 20}
        )

      peer_ref = Hermetic.watch(peer)

      # It dials again, and again.
      assert_receive {:meddled, 1}, 5_000
      assert_receive {:meddled, 2}, 5_000
      assert_receive {:meddled, 3}, 5_000
      refute_received {:hermetic, ^peer_ref, :replaced}
      assert Hermetic.Test.Peers.info(peer).status == :down

      GenServer.stop(peer)
      GenServer.stop(listener)
    end
  end

  describe "S3: no one without the secret stops a client, once it is up either" do
    # Found by the same model (live_replaced_authentic): the :replaced
    # frame on a live connection carried no proof either.
    test "a bare :replaced written to a live connection ends it, and the client dials again" do
      secret = :crypto.strong_rand_bytes(32)
      {:ok, listener} = Hermetic.listen(contract: V1, transport: :tcp, port: 0, secret: secret)
      real = Hermetic.address(listener)

      {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)
      test = self()
      spawn_link(fn -> inject(listen, real, test, 1) end)

      {:ok, peer} =
        Hermetic.connect(
          contract: V1,
          transport: :tcp,
          anyone: true,
          host: "127.0.0.1",
          port: port,
          secret: secret,
          backoff_ms: {10, 20}
        )

      peer_ref = Hermetic.watch(peer)

      assert_receive {:injected, 1}, 5_000
      assert_receive {:injected, 2}, 5_000
      assert_receive {:injected, 3}, 5_000
      refute_received {:hermetic, ^peer_ref, :replaced}

      GenServer.stop(peer)
      GenServer.stop(listener)
    end

    test "the server's own :replaced, under its proof, still stops the one replaced" do
      secret = :crypto.strong_rand_bytes(32)

      {:ok, listener} =
        Hermetic.listen(
          contract: V1,
          transport: :tcp,
          anyone: true,
          port: 0,
          secret: secret,
          authenticate: fn hello -> {:ok, hello.id} end
        )

      dial = fn ->
        {:ok, peer} =
          Hermetic.connect(
            contract: V1,
            transport: :tcp,
            anyone: true,
            host: "127.0.0.1",
            port: Hermetic.address(listener),
            secret: secret,
            hello: %{id: "same"}
          )

        peer
      end

      first = dial.()
      assert eventually(fn -> Hermetic.Test.Peers.info(first).status == :up end)
      first_ref = Hermetic.watch(first)
      assert_receive {:hermetic, ^first_ref, :up}

      second = dial.()
      assert_receive {:hermetic, ^first_ref, :replaced}, 5_000
      assert eventually(fn -> Hermetic.Test.Peers.info(second).status == :up end)

      Enum.each([first, second], &GenServer.stop/1)
      GenServer.stop(listener)
    end
  end

  describe "found by Lean (laws/)" do
    defp compile(body) do
      Code.compile_string("""
      defmodule Hermetic.AuditTest.C#{System.unique_integer([:positive])} do
        use Hermetic.Contract
        #{body}
      end
      """)
    end

    # `{:list, :integer, max: -1}` compiled, and the seal then let `[]`
    # through a bound of minus one.
    test "a size below zero, or a range that holds nothing, doesn't compile" do
      for body <- [
            "cast :a, [l: {:list, :integer, max: -1}], from: :client",
            "cast :a, [s: {:string, max: -1}], from: :client",
            "cast :a, [b: {:binary, max: -5}], from: :client",
            "cast :a, [m: {:map_of, :string, :integer, max: -1}], from: :client",
            "cast :a, [p: {:plain, max: -1}], from: :client",
            "cast :a, [n: {:integer, min: 5, max: 4}], from: :client"
          ] do
        assert_raise CompileError, ~r/is not an option/, fn -> compile(body) end
      end

      assert [_ | _] = compile("cast :a, [n: {:integer, min: -5, max: -1}], from: :client")
      assert [_ | _] = compile("cast :a, [l: {:list, :integer, max: 0}], from: :client")
    end
  end

  describe "a slow authenticate holds no slot forever" do
    # authenticate: ran with no time limit, in the peer itself: one that
    # never answered held its connection, and one of max_peers, forever.
    test "past authenticate_timeout the client is refused :not_allowed, and the function stopped" do
      test = self()

      {:ok, listener} =
        Hermetic.listen(
          contract: V1,
          transport: :tcp,
          anyone: true,
          port: 0,
          authenticate_timeout: 200,
          authenticate: fn _hello ->
            send(test, {:authenticating, self()})
            Process.sleep(:infinity)
          end
        )

      log =
        capture_log(fn ->
          assert {s, {:refused, :not_allowed}} =
                   Wire.handshake(Hermetic.address(listener), contract: V1)

          :gen_tcp.close(s)
        end)

      assert_received {:authenticating, pid}
      assert eventually(fn -> not Process.alive?(pid) end)
      assert log =~ "authenticate"
      assert eventually(fn -> Hermetic.peers(listener) == [] end)
      GenServer.stop(listener)
    end

    test "authenticate_timeout must be milliseconds" do
      Process.flag(:trap_exit, true)

      assert %ArgumentError{message: message} =
               assert_raise(ArgumentError, fn ->
                 Hermetic.listen(
                   contract: V1,
                   transport: :tcp,
                   anyone: true,
                   port: 0,
                   authenticate_timeout: -1
                 )
               end)

      assert message =~ "authenticate_timeout"
    end
  end

  describe "a client makes sure it reached the server it meant" do
    # The handshake doesn't name the server (formal/handshake's
    # intended_server): any server with the secret and contract could
    # answer. The server's hello is under its proof, so the client checks
    # it before sending its own.
    @secret :crypto.strong_rand_bytes(32)

    defp greeting_server(site) do
      test = self()

      {:ok, listener} =
        Hermetic.listen(
          contract: Greeting,
          transport: :tcp,
          anyone: true,
          port: 0,
          secret: @secret,
          hello: %{site: site},
          authenticate: fn hello ->
            send(test, {:server_authenticated, hello})
            {:ok, hello.id}
          end
        )

      listener
    end

    defp expecting(site, opts) do
      test = self()

      Keyword.merge(
        [
          contract: Greeting,
          transport: :tcp,
          anyone: true,
          host: "127.0.0.1",
          secret: @secret,
          hello: %{id: "c"},
          backoff_ms: {10, 20},
          authenticate: fn server_hello ->
            send(test, {:checked, server_hello})
            if server_hello.site == site, do: :ok, else: {:error, :wrong_site}
          end
        ],
        opts
      )
    end

    test "one that reaches another server never sends its hello, and keeps dialing" do
      listener = greeting_server("b")
      {:ok, c} = Hermetic.connect(expecting("a", port: Hermetic.address(listener)))

      for _ <- 1..3, do: assert_receive({:checked, %{site: "b"}}, 2_000)
      refute_received {:server_authenticated, _}
      assert Hermetic.Test.Peers.info(c).status == :down
      assert Hermetic.peers(listener) == []

      GenServer.stop(c)
      GenServer.stop(listener)
    end

    test "one that reaches the server it meant comes up" do
      listener = greeting_server("a")
      {:ok, c} = Hermetic.connect(expecting("a", port: Hermetic.address(listener)))

      assert_receive {:checked, %{site: "a"}}, 2_000
      assert_receive {:server_authenticated, %{id: "c"}}, 2_000
      assert eventually(fn -> Hermetic.Test.Peers.info(c).status == :up end)

      GenServer.stop(c)
      GenServer.stop(listener)
    end

    test "the handshake says why, and closes before the client's proof" do
      listener = greeting_server("b")
      opts = expecting("a", port: Hermetic.address(listener))
      instance = :crypto.strong_rand_bytes(16)

      dial = fn opts ->
        {:ok, t} = Hermetic.Transport.connect(:tcp, "127.0.0.1", opts[:port], opts, 1_000)
        Hermetic.Handshake.client(t, opts, Greeting, %{id: "c"}, instance)
      end

      assert {:error, {:server_refused, :wrong_site}} = dial.(opts)

      capture_log(fn ->
        assert {:error, {:server_refused, :raised}} =
                 dial.(Keyword.put(opts, :authenticate, fn _ -> raise "no" end))
      end)

      test = self()

      slow = fn _ ->
        send(test, {:slow, self()})
        Process.sleep(:infinity)
      end

      capture_log(fn ->
        assert {:error, {:server_refused, :timeout}} =
                 dial.(
                   opts
                   |> Keyword.put(:authenticate, slow)
                   |> Keyword.put(:authenticate_timeout, 100)
                 )
      end)

      assert_received {:slow, pid}
      assert eventually(fn -> not Process.alive?(pid) end)
      refute_received {:server_authenticated, _}
      GenServer.stop(listener)
    end
  end

  describe "who the link says the other end is" do
    # The seam certificates for each node will use: an authenticate that
    # takes two is given what the link knows of the other end. Over TLS
    # with certificates asked for, that is the certificate it presented,
    # which TLS has already checked against the authority.
    test "an authenticate of two is given the certificate, on both sides" do
      [{:Certificate, der, _}] = :public_key.pem_decode(File.read!("#{@tls}/cert.pem"))
      test = self()

      {:ok, listener} =
        Hermetic.listen(
          contract: V1,
          port: 0,
          transport: :tls,
          socket: [
            certfile: ~c"#{@tls}/cert.pem",
            keyfile: ~c"#{@tls}/key.pem",
            verify: :verify_peer,
            fail_if_no_peer_cert: true,
            cacertfile: ~c"#{@tls}/ca.pem"
          ],
          authenticate: fn _hello, identity ->
            send(test, {:server_saw, identity})
            {:ok, :crypto.hash(:sha256, identity.certificate)}
          end
        )

      {:ok, peer} =
        Hermetic.connect(
          contract: V1,
          host: "localhost",
          port: Hermetic.address(listener),
          transport: :tls,
          socket: [
            verify: :verify_peer,
            cacertfile: ~c"#{@tls}/ca.pem",
            certfile: ~c"#{@tls}/cert.pem",
            keyfile: ~c"#{@tls}/key.pem"
          ],
          authenticate: fn _hello, identity ->
            send(test, {:client_saw, identity})
            :ok
          end
        )

      assert eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end)
      assert_received {:server_saw, %{link: :tls, certificate: ^der}}
      assert_received {:client_saw, %{link: :tls, certificate: ^der}}

      # The id is the certificate's, not a name the client chose to say.
      assert [{id, _}] = Hermetic.Test.Listening.peers(listener)
      assert id == :crypto.hash(:sha256, der)

      GenServer.stop(peer)
      GenServer.stop(listener)
    end

    test "over a link with no certificates it is given none" do
      test = self()

      {:ok, listener} =
        Hermetic.listen(
          contract: V1,
          transport: :tcp,
          anyone: true,
          port: 0,
          authenticate: fn _hello, identity ->
            send(test, {:saw, identity})
            {:ok, :anyone}
          end
        )

      {:ok, peer} =
        Hermetic.connect(
          contract: V1,
          transport: :tcp,
          anyone: true,
          host: "127.0.0.1",
          port: Hermetic.address(listener)
        )

      assert eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end)
      assert_received {:saw, %{link: :tcp, certificate: nil}}
      GenServer.stop(peer)
      GenServer.stop(listener)
    end
  end

  describe "small things" do
    test "a role that is neither is refused by name, not a crash in init" do
      Process.flag(:trap_exit, true)

      assert %ArgumentError{message: message} =
               assert_raise(ArgumentError, fn ->
                 Hermetic.Peer.start_link(
                   contract: V1,
                   transport: :tcp,
                   anyone: true,
                   role: :both,
                   host: "127.0.0.1",
                   port: 1
                 )
               end)

      assert message =~ "role:"
    end

    test "a listener says where it listens until it stops, even once its socket has gone" do
      Process.flag(:trap_exit, true)
      {:ok, listener} = Hermetic.listen(contract: V1, transport: :tcp, anyone: true, port: 0)
      port = Hermetic.address(listener)
      assert is_integer(port)

      # Where it listens is read from Hermetic.Listeners, not asked of
      # the socket: closed under it, the listener still says where until
      # its acceptor notices and it stops.
      acceptor = Hermetic.Test.Listening.acceptor(listener)
      :erlang.suspend_process(acceptor)
      Hermetic.Transport.close(Hermetic.Test.Listening.socket(listener))
      assert Hermetic.address(listener) == port

      log =
        capture_log(fn ->
          :erlang.resume_process(acceptor)
          assert_receive {:EXIT, ^listener, :shutdown}, 5_000
        end)

      assert log =~ "listening socket closed"
      assert Hermetic.address(listener) == nil
    end
  end
end
