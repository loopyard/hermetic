# Contracts for the attacks below. Defined here, not in test/support, so
# nothing else in the suite sees them.

defmodule Hermetic.ShapesAttack.Big do
  @moduledoc false
  # A contract with a few hundred messages. Its shape is larger than the
  # 64 KB `max_hello` that caps every frame of the handshake.
  use Hermetic.Contract, name: "shapes.big"

  for i <- 1..600 do
    cast(:"big_m#{i}", [a: {:string, max: 10}, b: :integer], from: :client)
  end
end

defmodule Hermetic.ShapesAttack.BigGrown do
  @moduledoc false
  # Big, plus one message: the next deploy of it.
  use Hermetic.Contract, name: "shapes.big"

  for i <- 1..600 do
    cast(:"big_m#{i}", [a: {:string, max: 10}, b: :integer], from: :client)
  end

  cast(:big_extra, [a: :string], from: :client)
end

defmodule Hermetic.ShapesAttack.Small do
  @moduledoc false
  # An older, smaller build of Big: the first hundred messages.
  use Hermetic.Contract, name: "shapes.big"

  for i <- 1..100 do
    cast(:"big_m#{i}", [a: {:string, max: 10}, b: :integer], from: :client)
  end
end

defmodule Hermetic.ShapesAttack.Ints do
  @moduledoc false
  use Hermetic.Contract, name: "shapes.numbers"
  call(:pick, [n: {:one_of, [1, 2]}], from: :client, reply: [ok: []])
  call(:other, [], from: :client, reply: [ok: []])
end

defmodule Hermetic.ShapesAttack.Floats do
  @moduledoc false
  # Ints, but the values are floats: a different contract (its
  # fingerprint differs), and a different message.
  use Hermetic.Contract, name: "shapes.numbers"
  call(:pick, [n: {:one_of, [1.0, 2.0]}], from: :client, reply: [ok: []])
  call(:other, [], from: :client, reply: [ok: []])
  cast(:new_one, [], from: :client)
end

defmodule Hermetic.ShapesAttack.Numbers do
  @moduledoc false
  def pick(_n), do: :ok
  def other, do: :ok
  def new_one, do: :ok
end

defmodule Hermetic.ShapesAttack.FloatsRouter do
  @moduledoc false
  use Hermetic.Router, contract: Hermetic.ShapesAttack.Floats, role: :server
  call(:pick, Hermetic.ShapesAttack.Numbers, :pick)
  call(:other, Hermetic.ShapesAttack.Numbers, :other)
  cast(:new_one, Hermetic.ShapesAttack.Numbers, :new_one)
end

defmodule Hermetic.ShapesAttack.Atoms do
  @moduledoc false
  use Hermetic.Contract, name: "shapes.tiers"
  call(:pick, [tier: {:one_of, [:paid]}], from: :client, reply: [ok: []])
end

defmodule Hermetic.ShapesAttack.Tuples do
  @moduledoc false
  # Accepts the tuple {"paid"}, not the atom :paid. A different contract.
  use Hermetic.Contract, name: "shapes.tiers"
  call(:pick, [tier: {:one_of, [{"paid"}]}], from: :client, reply: [ok: []])
end

defmodule Hermetic.ShapesAttack.TuplesRouter do
  @moduledoc false
  use Hermetic.Router, contract: Hermetic.ShapesAttack.Tuples, role: :server
  call(:pick, Hermetic.ShapesAttack.Numbers, :pick)
end

defmodule Hermetic.ShapesAttackTest do
  @moduledoc """
  Attacks on contract-shape negotiation (handshake revision 3).

  Tests tagged `@tag :red` fail against the code at 22845e0: each is a
  bug, with the attack and its impact in a comment. The rest are probes
  that held up, kept for coverage.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties
  import StreamData

  alias Hermetic.Contract
  alias Hermetic.ShapesAttack.{Big, BigGrown, Small, Ints, Floats, FloatsRouter}
  alias Hermetic.ShapesAttack.{Atoms, Tuples, TuplesRouter}
  alias Hermetic.Test.{Greeting, GreetingRouter, V1, V2, ServerRouter, Wire}

  @moduletag timeout: 300_000

  @secret :crypto.strong_rand_bytes(32)
  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)
  @runs String.to_integer(System.get_env("FUZZ_RUNS", "100"))

  defp listen(opts) do
    defaults = [contract: V1, router: ServerRouter, transport: :tcp, anyone: true, port: 0]

    listener =
      start_supervised!({Hermetic.Listener, Keyword.merge(defaults ++ @fast_listener, opts)},
        id: make_ref()
      )

    {listener, Hermetic.address(listener)}
  end

  defp dial(port, opts) do
    defaults = [contract: V1, transport: :tcp, anyone: true, host: "127.0.0.1", port: port]
    start_supervised!({Hermetic.Peer, Keyword.merge(defaults ++ @fast, opts)}, id: make_ref())
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp up?(peer), do: Hermetic.Test.Peers.info(peer).status == :up

  defp server_peers(listener) do
    sup = Hermetic.Test.Listening.peer_sup(listener)
    for {_, pid, _, _} <- DynamicSupervisor.which_children(sup), is_pid(pid), do: pid
  end

  defp fake_server do
    {:ok, fake} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(fake)
    {fake, port}
  end

  # ------------------------------------------------------------------
  # RED 1 and 2: a contract whose shape doesn't fit in max_hello can
  # never connect to a peer whose shape differs.
  # ------------------------------------------------------------------

  describe "a large contract" do
    test "its shape fits in max_hello_bytes: a digest for each message" do
      # Was over 64 KB when a shape carried every definition in full.
      assert byte_size(:erlang.term_to_binary(Big.__hermetic__(:shape))) < 48_000
      # Two builds of it that differ by one message share all the rest.
      assert {:ok, shared} = Contract.shared(Big, BigGrown.__hermetic__(:shape))
      assert MapSet.size(shared) == 600
      # At ~110 bytes a message for these tiny casts (more for real ones
      # with replies), a few hundred messages are enough.
    end

    test "a grown client can't connect to the server it grew from" do
      # BUG. The client sends its whole shape inside the proof frame, and
      # the server reads that frame with packet_size = max_hello (64 KB).
      # With the same fingerprint the handshake never carries a shape, so
      # every test with one build passes; the first deploy that adds a
      # message to a contract this size makes every upgraded client fail
      # the handshake (the frame is refused as too large) and retry
      # forever. Impact: availability; exactly at rollout, when shape
      # negotiation is meant to help, it takes the service down.
      {_listener, port} = listen(contract: Big, router: nil)
      client = dial(port, contract: BigGrown)

      assert eventually(fn -> up?(client) end, 150),
             "a client one message ahead of its server never connected"
    end

    test "an old, small client can't connect to a large server; the server thinks it did" do
      # BUG. The same cap the other way: the server sends its shape with
      # :ready, and the client still reads with packet_size = max_hello.
      # Worse, the server has already run authenticate, registered the id
      # (replacing any live connection under it) and gone :up before the
      # client fails, so the server side flaps up/down on every retry.
      test = self()

      :telemetry.attach(
        "shapes-attack-up",
        [:hermetic, :connection, :up],
        fn _, _, meta, _ -> send(test, {:up, meta.role}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("shapes-attack-up") end)

      {_listener, port} = listen(contract: Big, router: nil)
      client = dial(port, contract: Small)

      client_up = eventually(fn -> up?(client) end, 150)
      server_went_up = receive(do: ({:up, :server} -> true), after: (0 -> false))

      assert client_up,
             "the client never connected (server went up anyway: #{server_went_up})"
    end
  end

  # ------------------------------------------------------------------
  # RED 3: shared/2 compares definitions with ==, so 1 and 1.0 match.
  # ------------------------------------------------------------------

  describe "what counts as alike" do
    test "a message both call shared is refused by the side that receives it" do
      # BUG. Contract.shared/2 keeps a message when
      # `Map.get(messages, name) == definition`. `==` says 1 == 1.0, so
      # `{:one_of, [1, 2]}` and `{:one_of, [1.0, 2.0]}` are "described
      # exactly alike" though they accept disjoint values (Codec checks
      # one_of with `in`, which is exact). The fingerprints differ, so the
      # handshake negotiates, both sides list :pick as shared, and every
      # :pick the client sends is refused on arrival. S8 promises a
      # shared message is one both describe exactly alike; this breaks
      # :not_shared's guarantee that a sendable message is understood.
      # Severity low (needs int/float one_of or similar); fix: compare
      # with === (or compare canonical encodings).
      {listener, port} = listen(contract: Floats, router: FloatsRouter)
      client = dial(port, contract: Ints)
      assert eventually(fn -> up?(client) end)

      assert eventually(fn -> server_peers(listener) != [] end)
      [server] = server_peers(listener)
      # Fixed: shapes compare digests of the exact bytes, so 1 and 1.0
      # differ, :pick is shared by neither, and it is never sent.
      refute :pick in Hermetic.Test.Peers.info(client).shared
      refute :pick in Hermetic.Test.Peers.info(server).shared
      assert {:error, :not_shared} = Hermetic.call(client, {:pick, 1})
    end

    test "diff/2 says two contracts are the same that refuse each other" do
      # BUG (tooling). docs/evolving.md tells you to gate deploys on
      # `diff(published, Contract).same?` and `.changed == []`. diff/2
      # compares pins with ==; shared/2 matches them exactly (^). Pins
      # [scale: 1] and [scale: 1.0] pass the diff and are refused at the
      # handshake (:contract_mismatch). Fix: compare with === in diff, or
      # define diff in terms of shared/2.
      [{one, _}, {other, _}] =
        Code.compile_string("""
        defmodule Hermetic.ShapesAttack.ScaleInt do
          use Hermetic.Contract, name: "scale", pins: [scale: 1]
          cast :note, [text: :string], from: :client
        end
        defmodule Hermetic.ShapesAttack.ScaleFloat do
          use Hermetic.Contract, name: "scale", pins: [scale: 1.0]
          cast :note, [text: :string], from: :client
        end
        """)

      assert {:error, :contract_mismatch} = Contract.shared(one, other.__hermetic__(:shape))
      refute Contract.diff(one, other).same?, "diff says same?, the handshake refuses"
    end

    test "an atom and a one-element string tuple are the same in a shape" do
      # BUG. Contract.shape/4 writes an atom as {"name"} so a peer's shape
      # decodes without making atoms; but a value that is already a tuple
      # {"name"} is written the same way. {:one_of, [:paid]} and
      # {:one_of, [{"paid"}]} get one shape and one fingerprint, so peers
      # with these two contracts think they are the same contract
      # (shared: :all) and every :pick is refused on arrival. The same
      # holds for pins ([unit: :cents] vs [{{"unit"}, {"cents"}}]), which
      # are exactly what is meant to tell contracts apart. Severity low
      # (needs a tuple in one_of or pins); fix: an encoding that is
      # injective, e.g. {"atom", name} with a tag tuples can't forge, or
      # tag every tuple.
      refute Atoms.__hermetic__(:fingerprint) == Tuples.__hermetic__(:fingerprint),
             "two different contracts have the same fingerprint"
    end

    test "the atom/tuple contracts share nothing on the wire, so they refuse each other" do
      {_listener, port} = listen(contract: Tuples, router: TuplesRouter)
      client = dial(port, contract: Atoms)
      refute eventually(fn -> up?(client) end, 25)
    end
  end

  # ------------------------------------------------------------------
  # RED 6: the server's shape is under no proof.
  # ------------------------------------------------------------------

  describe "one in the middle, with a secret, over TCP" do
    test "can rewrite the server's shape so the client shares less than both do" do
      # BUG (claim vs. code). docs/security.md: "A fingerprint can't be
      # swapped to make the two sides share less than they do, because
      # both are in both proofs." The fingerprints are; the server's
      # shape, sent in {:ready, shape}, is not in any proof. A relay that
      # holds no secret passes the handshake through and rewrites only
      # :ready. Here it leaves the client sharing only :whoami while the
      # server shares six messages; it could equally hand the client its
      # own shape so it sends messages the server will refuse. Over plain
      # TCP security.md already concedes a relay can speak after the
      # handshake, so severity low; over TLS the channel binding stops it.
      # Fix: the server's :ready carries an HMAC over the transcript, the
      # client's proof and its shape (or narrow the doc's claim).
      {listener, real} = listen(contract: V1, secret: @secret)
      {fake, port} = fake_server()
      client = dial(port, contract: V2, secret: @secret)

      relay =
        spawn_link(fn ->
          {:ok, c} = :gen_tcp.accept(fake, 5_000)
          up = Wire.open(real)

          pass = fn from, to ->
            {:ok, f} = :gen_tcp.recv(from, 0, 5_000)
            :ok = :gen_tcp.send(to, f)
          end

          pass.(c, up)
          pass.(up, c)
          pass.(c, up)

          {:ok, ready} = :gen_tcp.recv(up, 0, 5_000)
          {:ready, bytes, mac} = :erlang.binary_to_term(ready)
          {shape, window} = :erlang.binary_to_term(bytes)
          shape = update_in(shape["messages"], &Map.take(&1, ["whoami"]))
          :ok = Wire.send_term(c, {:ready, :erlang.term_to_binary({shape, window}), mac})

          # Then pass everything through, both ways.
          :ok = :inet.setopts(c, active: true)
          :ok = :inet.setopts(up, active: true)
          shuttle(c, up)
        end)

      _ = {relay, listener}

      # Fixed: :ready carries the server's proof over its shape, so the
      # rewritten one is refused and the client never comes up on it.
      refute eventually(fn -> up?(client) end, 25),
             "one in the middle rewrote the server's shape and the client took it"
    end
  end

  defp shuttle(a, b) do
    receive do
      {:tcp, ^a, f} -> :gen_tcp.send(b, f) && shuttle(a, b)
      {:tcp, ^b, f} -> :gen_tcp.send(a, f) && shuttle(a, b)
      _ -> :ok
    end
  end

  # ------------------------------------------------------------------
  # Probes that held up.
  # ------------------------------------------------------------------

  describe "hostile shapes at the server (no secret, so they are decoded)" do
    setup do
      {listener, port} = listen([])
      %{listener: listener, port: port}
    end

    test "odd fingerprints: wrong types and sizes are refused", %{port: port} do
      for print <- [nil, 1, :greeting, String.duplicate("a", 65), ["x"], {"x"}, %{}] do
        {s, answer} = Wire.handshake(port, contract: V1, print: print)
        assert answer == {:refused, :not_a_hello}, "#{inspect(print)}: #{inspect(answer)}"
        :gen_tcp.close(s)
      end

      # 64 bytes, and empty: allowed, then negotiated.
      for print <- [String.duplicate("a", 64), ""] do
        {s, answer} =
          Wire.handshake(port, contract: V1, print: print, shape: V1.__hermetic__(:shape))

        assert {:ready, shape} = answer
        assert shape == V1.__hermetic__(:shape)
        :gen_tcp.close(s)
      end
    end

    test "same fingerprint with a shape, other fingerprint with none", %{port: port} do
      shape = V1.__hermetic__(:shape)
      assert {_, {:refused, :bad_hello}} = Wire.handshake(port, contract: V1, shape: shape)
      assert {_, {:refused, :bad_hello}} = Wire.handshake(port, contract: V1, shape: :x)
      assert {_, {:refused, :contract_mismatch}} = Wire.handshake(port, contract: V1, print: "x")
    end

    test "malformed shapes are refused, the peer doesn't crash", %{listener: listener, port: port} do
      shape = V1.__hermetic__(:shape)
      deep = Enum.reduce(1..9_000, [], fn _, acc -> [acc] end)

      hostile = [
        :x,
        1,
        "shape",
        [],
        {shape},
        %{},
        %{"name" => "demo"},
        %{"name" => "demo", "pins" => []},
        %{"name" => "demo", "pins" => [], "messages" => []},
        %{"name" => "demo", "pins" => [], "messages" => :all},
        %{"name" => "demo", "pins" => [], "messages" => %{"grant" => deep}},
        %{"name" => "demo", "pins" => deep, "messages" => shape["messages"]},
        %{"name" => deep, "pins" => [], "messages" => shape["messages"]},
        %{"name" => "demo", "pins" => [], "messages" => %{"no_such" => 1, :grant => 1}},
        %{"name" => "demo", "pins" => [], "messages" => Map.new(1..3_000, &{"m#{&1}", &1})},
        %{"name" => "other", "pins" => [], "messages" => shape["messages"]},
        %{"name" => "demo", "pins" => [], "messages" => %{__struct__: URI}},
        Map.put(shape, "hello", deep)
      ]

      for theirs <- hostile do
        {s, answer} = Wire.handshake(port, contract: V1, print: "different", shape: theirs)

        assert match?({:refused, r} when r in [:contract_mismatch, :wrong_contract], answer) or
                 match?({:ready, _}, answer),
               "#{inspect(answer)}"

        if match?({:ready, _}, answer), do: assert(answer == {:ready, shape})
        :gen_tcp.close(s)
      end

      assert Process.alive?(listener)
      assert eventually(fn -> server_peers(listener) == [] end)
    end

    test "a shape that copies only the server's name, pins and one message gets its whole shape",
         %{port: port} do
      # Expected: shapes go to a side that is "proven", and with no secret
      # that is anyone. Documented, so a probe, not a bug.
      shape = V1.__hermetic__(:shape)
      theirs = update_in(shape["messages"], &Map.take(&1, ["boom"]))
      assert {s, {:ready, ^shape}} = Wire.handshake(port, contract: V1, print: "x", shape: theirs)
      assert {:fail, 0, :refused} = ask(s, {:call, 0, {:grant, "a"}, nil})
    end

    test "with a secret, a stranger's shape is never decoded", %{} do
      {_listener, port} = listen(secret: @secret)
      {s, answer} = Wire.handshake(port, contract: V1, print: "x", shape: V1.__hermetic__(:shape))
      assert answer == {:refused, :not_allowed}
      :gen_tcp.close(s)
    end
  end

  describe "hostile :ready at the client" do
    test "malformed or mismatched shapes are refused and the client lives" do
      {fake, port} = fake_server()
      client = dial(port, contract: V1, backoff_ms: {5, 10})
      shape = V1.__hermetic__(:shape)

      readies = [
        {:ready, :x},
        {:ready, %{}},
        {:ready, Map.put(shape, "messages", [])},
        {:ready, Map.put(shape, "messages", %{})},
        {:ready, Map.put(shape, "pins", [1])},
        {:ready, Map.put(shape, "name", "x")},
        {:ready, nil},
        {:ready},
        :ready,
        {:refused, :whatever},
        {:refused, "text"}
      ]

      for ready <- readies do
        {:ok, s} = :gen_tcp.accept(fake, 5_000)
        {:ok, {:hello, 4, _, _, _}} = Wire.recv_term(s, 2_000)

        :ok =
          Wire.send_term(
            s,
            {:welcome, "different", :erlang.term_to_binary(%{}), :crypto.strong_rand_bytes(32),
             nil}
          )

        {:ok, {:proof, nil, bytes}} = Wire.recv_term(s, 2_000)
        assert {%{}, ^shape, _instance, _window} = :erlang.binary_to_term(bytes)
        ready = with {:ready, shape} <- ready, do: Wire.ready(shape)
        :ok = Wire.send_term(s, ready)
        assert {:error, :closed} = :gen_tcp.recv(s, 0, 1_000), inspect(ready)
        refute up?(client)
        assert Process.alive?(client)
      end
    end

    test "a same-fingerprint server that sends a shape anyway is refused" do
      {fake, port} = fake_server()
      client = dial(port, contract: V1)
      {:ok, s} = :gen_tcp.accept(fake, 5_000)
      {:ok, {:hello, 4, _, print, _}} = Wire.recv_term(s, 2_000)

      :ok =
        Wire.send_term(
          s,
          {:welcome, print, :erlang.term_to_binary(%{}), :crypto.strong_rand_bytes(32), nil}
        )

      {:ok, {:proof, nil, bytes}} = Wire.recv_term(s, 2_000)
      assert {%{}, nil, _instance, _window} = :erlang.binary_to_term(bytes)
      :ok = Wire.send_term(s, Wire.ready(V1.__hermetic__(:shape)))
      assert {:error, :closed} = :gen_tcp.recv(s, 0, 1_000)
      refute up?(client)
    end
  end

  describe ":not_shared" do
    test "never lets a message out, call or cast, and the server agrees" do
      {listener, port} = listen(contract: V1)
      client = dial(port, contract: V2, router: nil)
      assert eventually(fn -> up?(client) end)
      [server] = server_peers(listener)

      assert {:error, :not_shared} = Hermetic.call(client, {:grant, "a", "b"})
      # Even an argument list that would fit the other side's :grant.
      assert {:error, {:invalid, _}} = Hermetic.call(client, {:grant, "a"})
      assert Hermetic.Test.Peers.info(client).shared == Hermetic.Test.Peers.info(server).shared
      refute :grant in Hermetic.Test.Peers.info(server).shared
    end
  end

  describe "Contract.shared/2 on anything" do
    property "never raises, and only names this side's messages" do
      mine = V1.__hermetic__(:shape)
      names = Map.keys(mine["messages"])

      check all(theirs <- hostile_shape(mine), max_runs: @runs * 5) do
        case Contract.shared(V1, theirs) do
          {:ok, shared} ->
            assert Enum.all?(shared, &(Atom.to_string(&1) in names))
            assert MapSet.size(shared) > 0

          {:error, reason} ->
            assert reason in [:contract_mismatch, :wrong_contract]
        end
      end
    end
  end

  # ------------------------------------------------------------------
  # Fuzz: revision-3 handshake frames, with hostile shapes, at each step.
  # ------------------------------------------------------------------

  describe "fuzz" do
    property "a proven client's {hello, shape} payload, hostile, at a live listener" do
      {listener, port} =
        listen(
          contract: Greeting,
          router: GreetingRouter,
          hello: %{site: "here"},
          authenticate: fn
            %{id: id} -> {:ok, id, %{tier: :paid}}
            _ -> :error
          end
        )

      mine = Greeting.__hermetic__(:shape)
      warm(port)
      Process.put(:fuzz_atoms, [])

      check all(
              print <- one_of([constant(Wire.print(Greeting)), binary(max_length: 64)]),
              hello <- one_of([constant(%{id: "fuzz"}), any_term()]),
              shape <- one_of([constant(nil), hostile_shape(mine)]),
              payload <-
                frequency([
                  {6, constant(Wire.said(hello, shape)) |> map(&:erlang.term_to_binary/1)},
                  {1, any_term() |> map(&:erlang.term_to_binary/1)},
                  {1, new_atom()},
                  {1, binary(max_length: 64)}
                ]),
              then <- list_of(frame(), max_length: 3),
              max_runs: @runs
            ) do
        s = Wire.open(port)
        :ok = Wire.send_term(s, Wire.hello("greeting", print))
        {:ok, {:welcome, _, _, _, _}} = Wire.recv_term(s)
        :ok = Wire.send_term(s, {:proof, nil, payload})

        case Wire.recv_term(s) do
          {:ok, {:ready, bytes, _}} ->
            assert {theirs, {count, room}} = :erlang.binary_to_term(bytes)
            assert theirs == nil or theirs == mine
            assert is_integer(count) and count > 0 and is_integer(room) and room > 0

          {:ok, {:refused, r}} ->
            assert is_atom(r)

          {:error, _} ->
            :ok
        end

        Enum.each(then, &:gen_tcp.send(s, &1))
        :gen_tcp.close(s)
      end

      assert Process.alive?(listener)
      assert Enum.reject(Process.get(:fuzz_atoms, []), &(not exists?(&1))) == []

      assert eventually(
               fn -> Hermetic.peers(listener) |> Enum.reject(&(elem(&1, 0) == "warm")) == [] end,
               200
             ),
             "left behind: #{inspect(Hermetic.peers(listener))}"

      honest = dial(port, contract: Greeting, hello: %{id: "honest"})
      assert eventually(fn -> up?(honest) end)
      assert {:ok, {:you, "honest", :paid}} = Hermetic.call(honest, :me)
    end

    property "a fake server's welcome and :ready, hostile, at a live client" do
      {fake, port} = fake_server()
      mine = Greeting.__hermetic__(:shape)

      client =
        dial(port,
          contract: Greeting,
          hello: %{id: "c"},
          backoff_ms: {1, 5},
          connect_timeout: 500
        )

      Process.put(:fuzz_atoms, [])

      check all(
              print <- one_of([constant(Wire.print(Greeting)), binary(max_length: 64)]),
              hello <- one_of([constant(%{site: "x"}), any_term()]),
              ready <-
                frequency([
                  {4,
                   one_of([constant(nil), constant(mine), hostile_shape(mine)])
                   |> map(&:erlang.term_to_binary(Wire.ready(&1)))},
                  {2, frame()}
                ]),
              max_runs: @runs
            ) do
        {:ok, s} = :gen_tcp.accept(fake, 5_000)
        {:ok, {:hello, 4, _, _, _}} = Wire.recv_term(s, 2_000)

        :ok =
          Wire.send_term(
            s,
            {:welcome, print, :erlang.term_to_binary(hello), :crypto.strong_rand_bytes(32), nil}
          )

        case Wire.recv_term(s, 2_000) do
          {:ok, {:proof, nil, _}} -> :gen_tcp.send(s, ready)
          _ -> :ok
        end

        Process.sleep(5)
        assert Process.alive?(client)
        :gen_tcp.close(s)
        assert eventually(fn -> not up?(client) end)
      end

      assert Process.alive?(client)
      assert Enum.reject(Process.get(:fuzz_atoms, []), &(not exists?(&1))) == []
    end
  end

  defp ask(s, term) do
    :ok = Wire.send_term(s, term)
    ask_again(s)
  end

  defp ask_again(s) do
    case Wire.recv_term(s) do
      {:ok, t} -> if Wire.unasked?(t), do: ask_again(s), else: t
      e -> e
    end
  end

  defp warm(port) do
    honest = dial(port, contract: Greeting, hello: %{id: "warm"})
    assert eventually(fn -> up?(honest) end)
    {:ok, _} = Hermetic.call(honest, :me)
    {s, _} = Wire.handshake(port, contract: Greeting, print: "x", hello: %{id: "w"}, shape: %{})
    :gen_tcp.close(s)

    {s, _} =
      Wire.handshake(port,
        contract: Greeting,
        print: "x",
        hello: %{id: "w"},
        shape: Greeting.__hermetic__(:shape)
      )

    :gen_tcp.close(s)
  end

  defp exists?(name) do
    _ = String.to_existing_atom(name)
    true
  rescue
    ArgumentError -> false
  end

  ## Generators

  defp leaf do
    one_of([
      member_of([:hello, :ready, :call, :cast, :me, :shout, nil, true, false]),
      integer(),
      float(),
      binary(max_length: 32),
      member_of(["name", "pins", "messages", "hello", "me", "shout", "greeting"]),
      constant(make_ref()),
      constant(self())
    ])
  end

  defp any_term do
    tree(leaf(), fn child ->
      one_of([
        list_of(child, max_length: 5),
        list_of(child, max_length: 4) |> map(&List.to_tuple/1),
        map_of(child, child, max_length: 4)
      ])
    end)
  end

  # Shapes near this side's: its own with parts swapped, dropped or
  # mutated, so the generator reaches the paths past the name and pins.
  defp hostile_shape(mine) do
    msgs = mine["messages"]

    one_of([
      any_term(),
      constant(mine),
      fixed_map(%{
        "name" => one_of([constant(mine["name"]), any_term()]),
        "pins" => one_of([constant(mine["pins"]), any_term()]),
        "messages" =>
          one_of([
            constant(msgs),
            any_term(),
            map_of(one_of([member_of(Map.keys(msgs)), any_term()]), any_term(), max_length: 6),
            member_of(Map.keys(msgs))
            |> list_of(max_length: 4)
            |> map(&Map.take(msgs, &1)),
            tuple({member_of(Map.keys(msgs)), any_term()})
            |> map(fn {k, v} -> Map.put(msgs, k, v) end)
          ]),
        "hello" => one_of([constant(mine["hello"]), any_term()])
      })
    ])
  end

  defp new_atom do
    binary(min_length: 1, max_length: 30)
    |> map(fn name -> "zz_shapes_" <> Base.encode16(name) end)
    |> map(fn name ->
      Process.put(:fuzz_atoms, [name | Process.get(:fuzz_atoms, [])])
      <<131, 118, byte_size(name)::16, name::binary>>
    end)
  end

  defp frame do
    frequency([
      {4, any_term() |> map(&:erlang.term_to_binary/1)},
      {1, new_atom()},
      {1, binary(max_length: 100)},
      {1, any_term() |> map(&:erlang.term_to_binary(&1, compressed: 6))}
    ])
  end
end
