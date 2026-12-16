defmodule Hermetic.HandshakeModelTest.Spec do
  @moduledoc false
  # The handshake's proofs as docs/spec.md and the moduledoc of
  # Hermetic.Handshake write them, computed here without the code:
  #
  #   T     = canonical({revision, name, cversions, sversions, version, cnonce, snonce, binding})
  #   proof = hmac_sha256(secret, "hermetic " <> label <> <<0>> <> <<byte_size(T)::32>> <> T <> bytes)
  #
  # The canonical encoding is written out again too (a tag, a 32-bit
  # size, the contents), for the four kinds T holds.

  def canonical(i) when is_integer(i), do: tagged(?i, Integer.to_string(i))
  def canonical(b) when is_binary(b), do: tagged(?b, b)

  def canonical(l) when is_list(l),
    do: IO.iodata_to_binary([?l, <<length(l)::32>> | Enum.map(l, &canonical/1)])

  def canonical(t) when is_tuple(t) do
    items = t |> Tuple.to_list() |> Enum.map(&canonical/1)
    IO.iodata_to_binary([?t, <<tuple_size(t)::32>> | items])
  end

  defp tagged(tag, bytes), do: <<tag, byte_size(bytes)::32, bytes::binary>>

  def transcript(revision, name, cversions, sversions, version, cnonce, snonce, binding),
    do: canonical({revision, name, cversions, sversions, version, cnonce, snonce, binding})

  # The versions a side speaks, as they go on the wire: 32 bits each.
  def pack(versions), do: for(v <- versions, into: <<>>, do: <<v::32>>)
  def unpack(bytes), do: for(<<v::32 <- bytes>>, do: v)

  def mac(nil, _label, _t, _bytes), do: nil

  def mac(secret, label, t, bytes) when is_binary(label),
    do:
      :crypto.mac(:hmac, :sha256, secret, ["hermetic ", label, 0, <<byte_size(t)::32>>, t, bytes])

  # What canonical bytes of a tuple say about it: its arity, and its
  # first element when that is an integer.
  def arity(<<?t, n::32, _::binary>>), do: n

  def first_integer(<<?t, _::32, ?i, len::32, digits::binary-size(len), _::binary>>),
    do: String.to_integer(digits)
end

defmodule Hermetic.HandshakeModelTest.Link do
  @moduledoc false
  # A link with no socket under it, for driving Hermetic.Handshake's own
  # client/4 and server/4 at each other (or at a side written by hand)
  # inside one test, with a binding the test chooses. Every frame either
  # side sends is copied to the test process, so it sees the wire.
  @behaviour Hermetic.Transport

  @impl true
  def connect(_host, _port, _opts, _timeout), do: {:error, :scripted}
  @impl true
  def listen(_port, _opts), do: {:error, :scripted}
  @impl true
  def accept(_listen, _timeout), do: {:error, :scripted}

  @impl true
  def send(s, data) do
    bytes = IO.iodata_to_binary(data)
    Kernel.send(s.tap, {:tap, s.side, bytes})
    Kernel.send(s.to, {:scripted, s.out, bytes})
    :ok
  end

  @impl true
  def recv(%{in: ref}, timeout) do
    receive do
      {:scripted, ^ref, bytes} -> {:ok, bytes}
    after
      timeout -> {:error, :timeout}
    end
  end

  @impl true
  def close(_s), do: :ok
  @impl true
  def next(_s), do: :ok
  @impl true
  def give(_s, _pid), do: :ok
  @impl true
  def cap(_s, _size), do: :ok
  @impl true
  def port(_s), do: {:error, :scripted}
  @impl true
  def binding(s), do: s.binding
  @impl true
  def identity(_s), do: %{certificate: nil}
  @impl true
  def classify(_s, _message), do: :other
  @impl true
  def private!(_where, _opts, _role), do: :ok
end

defmodule Hermetic.HandshakeModelTest do
  @moduledoc """
  What ties formal/handshake (Tamarin) to the code.

  1. Golden vectors (formal/handshake/vectors.json): fixed inputs and the
     exact bytes of T and of every proof, by the formula the spec writes.
  2. The real `Hermetic.Handshake.client/4` and `server/4`, driven at each
     other over a link with no socket: every proof they put on the wire,
     and the T they end with, must be what that formula gives for the
     nonces they chose. (The nonces are random inside the code, so the
     code is held to the formula, and the formula to the vectors.)
  3. The model itself: its revision, its five labels, which frame uses
     which, and the arity of T, of every frame and of what each proof
     covers, read from handshake.spthy and compared with the code's.
  4. Each attack the model found, or that a control in it finds, played
     against the code (or named, where another test already does).

  When one of these fails, the handshake changed: change
  formal/handshake/handshake.spthy, docs/spec.md and test/support/wire.ex
  with it, run formal/handshake/run.sh, and write the vectors again
  (`WRITE_HANDSHAKE_VECTORS=1 mix test test/handshake_model_test.exs`).
  """
  use ExUnit.Case, async: true

  # TLS says why it refused a certificate, at :notice, every time.
  @moduletag :capture_log

  alias Hermetic.{Canonical, Codec, Handshake, Transport}
  alias Hermetic.HandshakeModelTest.{Link, Spec}

  @root Path.expand("..", __DIR__)
  @model Path.join(@root, "formal/handshake/handshake.spthy")
  @vectors Path.join(@root, "formal/handshake/vectors.json")
  @code Path.join(@root, "lib/hermetic/handshake.ex")

  @secret String.duplicate("k", 32)
  @old String.duplicate("o", 32)
  @new String.duplicate("n", 32)
  @tls_binding :binary.copy(<<0x33>>, 32)
  @update "the handshake and its model have drifted apart: change formal/handshake/handshake.spthy, " <>
            "docs/spec.md and test/support/wire.ex together, run formal/handshake/run.sh, and write " <>
            "the vectors again (WRITE_HANDSHAKE_VECTORS=1 mix test test/handshake_model_test.exs)"

  # Which frame each label is for, as the code uses them.
  @labels %{
    welcome: "server",
    proof: "client",
    ready: "ready",
    refused: "refused",
    replaced: "replaced"
  }

  # ---------------------------------------------------------------- vectors

  defp vector_inputs do
    [
      %{
        "case" => "tcp, one version",
        "name" => "demo",
        "cversions" => [1],
        "sversions" => [1],
        "version" => 1,
        "cnonce" => :binary.copy(<<0x11>>, 32),
        "snonce" => :binary.copy(<<0x22>>, 32),
        "binding" => <<>>,
        "secret" => @secret,
        "welcome_bytes" => :erlang.term_to_binary(%{site: "hq"}),
        "proof_bytes" =>
          :erlang.term_to_binary({%{id: "c"}, :binary.copy(<<0x44>>, 16), {7, 4096}}),
        "ready_bytes" => :erlang.term_to_binary({9, 8192}),
        "refused_bytes" => "replaced",
        "replaced_bytes" => ""
      },
      %{
        "case" => "tls, the highest version in common",
        "name" => "demo",
        "cversions" => [1, 2, 3],
        "sversions" => [2, 3, 4],
        "version" => 3,
        "cnonce" => :binary.copy(<<0x11>>, 32),
        "snonce" => :binary.copy(<<0x22>>, 32),
        "binding" => @tls_binding,
        "secret" => @secret,
        "welcome_bytes" => :erlang.term_to_binary(%{}),
        "proof_bytes" =>
          :erlang.term_to_binary({%{id: "c"}, :binary.copy(<<0x44>>, 16), {1_000, 16_777_216}}),
        "ready_bytes" => :erlang.term_to_binary({1_000, 16_777_216}),
        "refused_bytes" => "replaced",
        "replaced_bytes" => ""
      }
    ]
  end

  # Byte strings, in hex in the file; the name, the versions and the pick
  # are there as they are.
  @fields ~w(cnonce snonce binding secret welcome_bytes proof_bytes ready_bytes refused_bytes replaced_bytes)
  @plain ~w(name cversions sversions version)

  defp computed(input) do
    t =
      Spec.transcript(
        5,
        input["name"],
        input["cversions"],
        input["sversions"],
        input["version"],
        input["cnonce"],
        input["snonce"],
        input["binding"]
      )

    macs =
      for {frame, label} <- @labels, into: %{} do
        {Atom.to_string(frame), Spec.mac(input["secret"], label, t, input["#{frame}_bytes"])}
      end

    {t, macs}
  end

  defp hex(nil), do: nil
  defp hex(bytes), do: Base.encode16(bytes, case: :lower)
  defp unhex(nil), do: nil
  defp unhex(text), do: Base.decode16!(text, case: :lower)

  defp vectors_json do
    cases =
      for input <- vector_inputs() do
        {t, macs} = computed(input)

        %{
          "case" => input["case"],
          "inputs" =>
            Map.new(
              for(f <- @plain, do: {f, input[f]}) ++ for(f <- @fields, do: {f, hex(input[f])})
            ),
          "transcript" => hex(t),
          "macs" => Map.new(macs, fn {k, v} -> {k, hex(v)} end)
        }
      end

    %{
      "about" =>
        "Hermetic handshake golden vectors. T = canonical({revision, name, cversions, sversions, " <>
          "version, cnonce, snonce, binding}); mac = hmac_sha256(secret, \"hermetic \" <> label <> <<0>> <> " <>
          "<<byte_size(T)::32>> <> T <> bytes). Checked by test/handshake_model_test.exs; " <>
          "all byte strings in hex.",
      "revision" => 5,
      "transcript_arity" => 8,
      "labels" => Map.new(@labels, fn {k, v} -> {Atom.to_string(k), v} end),
      "cases" => cases
    }
  end

  if System.get_env("WRITE_HANDSHAKE_VECTORS") == "1" do
    test "writes the vectors" do
      File.write!(@vectors, IO.iodata_to_binary(:json.format(vectors_json())) <> "\n")
    end
  end

  describe "the golden vectors" do
    test "are what the spec's formula gives, and what the code's own encoder and live proof give" do
      stored = @vectors |> File.read!() |> JSON.decode!()
      assert stored["revision"] == 5, @update
      assert stored["transcript_arity"] == 8, @update

      assert stored["labels"] == Map.new(@labels, fn {k, v} -> {Atom.to_string(k), v} end),
             @update

      assert length(stored["cases"]) == length(vector_inputs())

      for {vector, input} <- Enum.zip(stored["cases"], vector_inputs()) do
        assert vector["case"] == input["case"]

        for f <- @fields,
            do: assert(unhex(vector["inputs"][f]) == input[f], "#{input["case"]}: input #{f}")

        for f <- @plain,
            do: assert(vector["inputs"][f] == input[f], "#{input["case"]}: input #{f}")

        {t, macs} = computed(input)
        assert hex(t) == vector["transcript"], "#{input["case"]}: T. " <> @update

        # The code's encoder makes the same T from the same terms.
        assert Canonical.encode(
                 {5, input["name"], input["cversions"], input["sversions"], input["version"],
                  input["cnonce"], input["snonce"], input["binding"]}
               ) == t

        for {frame, mac} <- macs do
          assert hex(mac) == vector["macs"][frame],
                 "#{input["case"]}: #{frame} proof. " <> @update
        end

        # The one proof the code makes from a T it is given: :replaced on
        # a live connection.
        assert Handshake.replaced_frame(input["secret"], t) ==
                 {:replaced, unhex(vector["macs"]["replaced"])},
               @update

        assert Handshake.replaced?(input["secret"], t, unhex(vector["macs"]["replaced"]))
        # Under every other label, the same T and bytes are no :replaced.
        for {frame, label} <- @labels, frame != :replaced do
          refute Handshake.replaced?(input["secret"], t, Spec.mac(@secret, label, t, "")),
                 "a #{label} proof passed as :replaced"
        end
      end

      # And nothing else in the file: it is exactly what this test writes.
      assert stored == vectors_json(), @update
    end
  end

  # ------------------------------------------------- the code, on the wire

  defp transport(socket), do: %Transport{mod: Link, kind: Link, socket: socket}

  # Runs `client` and `server`, each a function of a transport, at each
  # other. Gives both results and every frame each side sent.
  defp pair(binding, client, server) do
    cin = make_ref()
    sin = make_ref()
    tap = self()

    side = fn fun ->
      Task.async(fn ->
        receive do
          {:socket, socket} -> fun.(transport(socket))
        end
      end)
    end

    c = side.(client)
    s = side.(server)

    send(
      c.pid,
      {:socket, %{to: s.pid, out: sin, in: cin, tap: tap, side: :client, binding: binding}}
    )

    send(
      s.pid,
      {:socket, %{to: c.pid, out: cin, in: sin, tap: tap, side: :server, binding: binding}}
    )

    results = {Task.await(c, 10_000), Task.await(s, 10_000)}
    {results, frames(%{client: [], server: []})}
  end

  defp frames(acc) do
    receive do
      {:tap, side, bytes} ->
        frames(Map.update!(acc, side, &(&1 ++ [:erlang.binary_to_term(bytes)])))
    after
      0 -> acc
    end
  end

  defp callbacks(register),
    do: %{authenticate: fn hello -> {:ok, hello[:id], %{}} end, admit: fn _, _ -> register end}

  # Both sides speak the protocol "demo", version 1, unless `opts` say
  # otherwise.
  defp real_client(hello, opts) do
    fn t ->
      Handshake.client(
        t,
        opts ++ [connect_timeout: 1_000, protocol: "demo"],
        hello,
        :binary.copy(<<0x44>>, 16)
      )
    end
  end

  # server/4 sends no refusal itself; the peer does. So does this.
  defp real_server(hello, opts, register \\ :ok) do
    fn t ->
      result = Handshake.server(t, opts ++ [protocol: "demo"], hello, callbacks(register))

      with {:refuse, frame, _} <- result, do: Transport.send(t, Codec.encode(frame))
      result
    end
  end

  # Every proof on the wire of a run, checked against the formula.
  defp check_run(frames, results, secret, binding, opts) do
    [{:hello, revision, name, cversions, cnonce} | client_rest] = frames.client

    [{:welcome, version, sversions, welcome_bytes, snonce, welcome_mac} | server_rest] =
      frames.server

    cversions = Spec.unpack(cversions)
    sversions = Spec.unpack(sversions)

    t =
      Spec.transcript(revision, name, cversions, sversions, version, cnonce, snonce, binding)

    assert revision == 5

    # The pick is the highest version both said.
    assert version == Enum.max(Enum.filter(cversions, &(&1 in sversions))), @update
    assert welcome_mac == Spec.mac(secret, "server", t, welcome_bytes), @update

    case client_rest do
      [{:proof, proof_mac, proof_bytes}] ->
        assert proof_mac == Spec.mac(secret, "client", t, proof_bytes), @update

        assert {hello, instance, {casts, bytes}} = :erlang.binary_to_term(proof_bytes),
               "the client's proof covers {hello, instance, {max_casts, max_cast_bytes}}. " <>
                 @update

        assert is_map(hello) and instance == :binary.copy(<<0x44>>, 16)
        assert {casts, bytes} == opts[:client_window]

      [] ->
        :ok
    end

    case server_rest do
      [{:ready, ready_bytes, ready_mac}] ->
        assert ready_mac == Spec.mac(secret, "ready", t, ready_bytes), @update

        assert {casts, bytes} = :erlang.binary_to_term(ready_bytes),
               "ready covers {max_casts, max_cast_bytes}. " <> @update

        assert {casts, bytes} == opts[:server_window]

      [{:refused, :replaced, refused_mac}] ->
        assert refused_mac == Spec.mac(secret, "refused", t, "replaced"), @update

      [] ->
        :ok
    end

    {client_result, server_result} = results

    for {:ok, done} <- [client_result, server_result] do
      assert done.transcript == t, "the transcript either side ends with is T. " <> @update
      assert done.version == version, "the version either side ends on is the pick. " <> @update
    end

    t
  end

  @client_opts [max_casts: 7, max_cast_bytes: 4_096]
  @server_opts [max_casts: 9, max_cast_bytes: 8_192]
  @windows [client_window: {7, 4_096}, server_window: {9, 8_192}]

  describe "the code, driven at itself, proves what the formula says" do
    test "one version, no binding (TCP)" do
      {results, frames} =
        pair(
          <<>>,
          real_client(%{id: "c"}, [secret: @secret] ++ @client_opts),
          real_server(%{site: "hq"}, [secret: @secret] ++ @server_opts)
        )

      assert {{:ok, %{version: 1} = client}, {:ok, %{version: 1} = server}} = results
      assert client.window == {9, 8_192} and server.window == {7, 4_096}
      t = check_run(frames, results, @secret, <<>>, @windows)

      # And the frame on a live connection, over this T.
      assert Handshake.replaced_frame(@secret, t) ==
               {:replaced, Spec.mac(@secret, "replaced", t, "")}
    end

    test "different versions, a TLS binding: the highest both speak" do
      {results, frames} =
        pair(
          @tls_binding,
          real_client(%{id: "c"}, [secret: @secret, versions: [1, 2, 3]] ++ @client_opts),
          real_server(%{}, [secret: @secret, versions: [2, 3, 4]] ++ @server_opts)
        )

      assert {{:ok, %{version: 3}}, {:ok, %{version: 3}}} = results
      check_run(frames, results, @secret, @tls_binding, @windows)
    end

    test "no version in common: refused, and nothing is proven" do
      {results, frames} =
        pair(
          <<>>,
          real_client(%{id: "c"}, secret: @secret, versions: [1, 2]),
          real_server(%{}, secret: @secret, versions: [3])
        )

      assert {{:error, {:refused, :no_common_version}},
              {:refuse, {:refused, :no_common_version}, :no_common_version}} = results

      assert [{:hello, 5, "demo", _, _}] = frames.client
      assert [{:refused, :no_common_version}] = frames.server
    end

    test "a client with a list proves with the secret that verified the welcome" do
      {results, frames} =
        pair(
          <<>>,
          real_client(%{id: "c"}, [secret: [@new, @secret]] ++ @client_opts),
          real_server(%{site: "hq"}, [secret: @secret] ++ @server_opts)
        )

      assert {{:ok, %{secret: 1}}, {:ok, %{secret: 0}}} = results
      check_run(frames, results, @secret, <<>>, @windows)
    end

    test "a run the listener replaced is refused under the refused proof" do
      {results, frames} =
        pair(
          @tls_binding,
          real_client(%{id: "c"}, [secret: @secret] ++ @client_opts),
          real_server(
            %{site: "hq"},
            [secret: @secret] ++ @server_opts,
            {:error, :replaced}
          )
        )

      assert {{:error, {:refused, :replaced}}, {:refuse, {:refused, :replaced, _}, :replaced}} =
               results

      check_run(frames, results, @secret, @tls_binding, @windows)
    end

    test "with no secret (identity: alone) every proof is nil, and any proof is taken" do
      {results, frames} =
        pair(
          @tls_binding,
          real_client(%{id: "c"}, @client_opts),
          real_server(%{site: "hq"}, @server_opts)
        )

      assert {{:ok, _}, {:ok, _}} = results
      check_run(frames, results, nil, @tls_binding, @windows)
      assert [{:hello, _, _, _, _}, {:proof, nil, _}] = frames.client
      assert [{:welcome, _, _, _, _, nil}, {:ready, _, nil}] = frames.server
      assert Handshake.replaced_frame(nil, "any T") == {:replaced, nil}
      assert Handshake.replaced?(nil, "any T", :crypto.strong_rand_bytes(32))

      # The handshake proves nothing here: a proof of 32 random bytes
      # passes. What keeps strangers out is TLS demanding each end's
      # certificate (the model's tls-identity mode).
      {{_, server}, _} =
        pair(
          @tls_binding,
          by_hand_client(fn _t, bytes -> {:crypto.strong_rand_bytes(32), bytes} end),
          real_server(%{site: "hq"}, @server_opts)
        )

      assert {:ok, _} = server
    end
  end

  # ------------------------------------------------------ the model's facts

  # A small #ifdef evaluator, as Tamarin's: `A`, `not A`, `A & B`, `A | B`.
  defp preprocess(text, flags) do
    {lines, []} =
      text
      |> String.split("\n")
      |> Enum.reduce({[], []}, fn line, {out, stack} ->
        on = Enum.all?(stack, & &1)

        cond do
          String.starts_with?(line, "#ifdef ") ->
            cond = String.trim_leading(line, "#ifdef ")
            {out, [holds?(cond, flags) | stack]}

          String.starts_with?(line, "#else") ->
            [top | rest] = stack
            {out, [not top | rest]}

          String.starts_with?(line, "#endif") ->
            {out, tl(stack)}

          on ->
            {[line | out], stack}

          true ->
            {out, stack}
        end
      end)

    lines |> Enum.reverse() |> Enum.join("\n")
  end

  defp holds?(cond, flags) do
    cond
    |> String.split("|")
    |> Enum.any?(fn conj ->
      conj
      |> String.split("&")
      |> Enum.all?(fn lit ->
        case String.split(String.trim(lit)) do
          ["not", flag] -> flag not in flags
          [flag] -> flag in flags
        end
      end)
    end)
  end

  # The top-level items of the Tamarin tuple that starts at `text`'s
  # first character ("<").
  defp tuple_items("<" <> rest), do: split_items(rest, 0, "", [])

  defp split_items(">" <> _rest, 0, current, acc), do: Enum.reverse([String.trim(current) | acc])

  defp split_items("," <> rest, 0, current, acc),
    do: split_items(rest, 0, "", [String.trim(current) | acc])

  defp split_items(<<c::utf8, rest::binary>>, depth, current, acc) when c in [?<, ?(],
    do: split_items(rest, depth + 1, current <> <<c::utf8>>, acc)

  defp split_items(<<c::utf8, rest::binary>>, depth, current, acc) when c in [?>, ?)],
    do: split_items(rest, depth - 1, current <> <<c::utf8>>, acc)

  defp split_items(<<c::utf8, rest::binary>>, depth, current, acc),
    do: split_items(rest, depth, current <> <<c::utf8>>, acc)

  # Every tuple in `model` that starts with `<'tag',`, as its items.
  defp frames_tagged(model, tag) do
    ~r/<'#{tag}'(?=[,>])/
    |> Regex.scan(model, return: :index)
    |> Enum.map(fn [{at, _}] -> tuple_items(binary_part(model, at, byte_size(model) - at)) end)
  end

  defp macro_body(model, name) do
    [_, body] = Regex.run(~r/#{name}\([^)]*\) = (<[^\n]*)/, model)
    tuple_items(body)
  end

  defp the_one(list, what) do
    case Enum.uniq(list) do
      [one] -> one
      many -> flunk("the model says #{what} more than one way: #{inspect(many)}")
    end
  end

  # The label of the hmac inside a frame's items, and what it covers.
  defp mac_of(items) do
    hmac = Enum.find(items, &String.starts_with?(&1, "hmac("))
    [_, inner] = Regex.run(~r/^hmac\(k, (<.*>)\)$/, hmac)
    [label, t, bytes] = tuple_items(inner)
    [_, label] = Regex.run(~r/^lab\('(\w+)'\)$/, label)
    {label, t, bytes}
  end

  # What the model says, for one set of flags.
  defp model_facts(flags) do
    model = @model |> File.read!() |> preprocess(flags)

    t = macro_body(model, "tr")

    frame = fn tag ->
      the_one(Enum.map(frames_tagged(model, tag), &length/1), "#{tag}'s arity")
    end

    label = fn tag ->
      frames_tagged(model, tag)
      |> Enum.map(fn items -> elem(mac_of(items), 0) end)
      |> the_one("the label of #{tag}")
    end

    covered = fn tag ->
      frames_tagged(model, tag)
      |> Enum.map(fn items -> elem(mac_of(items), 2) end)
      |> the_one("what #{tag}'s proof covers")
    end

    windows =
      ~r/<(\$w\w+(?:, \$w\w+)*)>/
      |> Regex.scan(model)
      |> Enum.map(fn [_, inner] -> length(String.split(inner, ",")) end)

    %{
      transcript_arity: length(t),
      transcript_revision: hd(t),
      transcript_has_binding: List.last(t) == "tb(b)",
      hello_revision:
        frames_tagged(model, "hello")
        |> Enum.map(&Enum.at(&1, 1))
        |> the_one("the hello's revision"),
      arity: Map.new(~w(hello welcome proof ready refused replaced), &{&1, frame.(&1)}),
      labels: Map.new(~w(welcome proof ready refused replaced), &{&1, label.(&1)}),
      all_labels:
        ~r/lab\('(\w+)'\)/ |> Regex.scan(model) |> Enum.map(&List.last/1) |> MapSet.new(),
      refused_covers: covered.("refused"),
      replaced_covers: covered.("replaced"),
      proof_covers: length(macro_body(model, "cmac")),
      # What ready's proof covers, as the model's macro gives it for `ws`.
      ready_covers: Regex.run(~r/rmac\(ws\) = (\S+)/, model) |> List.last(),
      ready_carries: frames_tagged(model, "ready") |> Enum.map(&Enum.at(&1, 1)) |> MapSet.new(),
      # The lists of versions and the pick, where T holds them.
      transcript_versions: Enum.slice(t, 2, 3),
      welcome_versions:
        frames_tagged(model, "welcome") |> Enum.map(&Enum.slice(&1, 1, 2)) |> Enum.uniq(),
      window_arity: the_one(windows, "a window's arity")
    }
  end

  # What the code says: the labels as handshake.ex writes them, and the
  # rest from a run of the real client and server.
  defp code_facts do
    source = File.read!(@code)

    labels =
      ~r/\b(?:mac|proven)\((?:secret|&1), :(\w+)/
      |> Regex.scan(source)
      |> Enum.map(&List.last/1)
      |> MapSet.new()

    {results, frames} =
      pair(
        @tls_binding,
        real_client(%{id: "c"}, [secret: @secret, versions: [1, 2]] ++ @client_opts),
        real_server(%{}, [secret: @secret, versions: [2, 3]] ++ @server_opts)
      )

    {{:ok, %{transcript: t}}, {:ok, _}} = results
    [hello, {:proof, proof_mac, proof_bytes} = proof] = frames.client

    [
      {:welcome, _, _, welcome_bytes, _, welcome_mac} = welcome,
      {:ready, ready_bytes, ready_mac} = ready
    ] =
      frames.server

    {{:error, _}, {:refuse, {:refused, :replaced, refused_mac} = refused, _}} =
      elem(
        pair(
          @tls_binding,
          real_client(%{id: "c"}, secret: @secret),
          real_server(%{site: "hq"}, [secret: @secret], {:error, :replaced})
        ),
        0
      )

    replaced = Handshake.replaced_frame(@secret, t)

    # Which of the code's labels each proof on the wire is made under.
    under = fn mac, transcript, bytes ->
      Enum.filter(labels, &(Spec.mac(@secret, &1, transcript, bytes) == mac))
    end

    {proof_said, ready_said} =
      {:erlang.binary_to_term(proof_bytes), :erlang.binary_to_term(ready_bytes)}

    %{
      revision: elem(hello, 1),
      transcript_revision: Spec.first_integer(t),
      transcript_arity: Spec.arity(t),
      arity: %{
        "hello" => tuple_size(hello),
        "welcome" => tuple_size(welcome),
        "proof" => tuple_size(proof),
        "ready" => tuple_size(ready),
        "refused" => tuple_size(refused),
        "replaced" => tuple_size(replaced)
      },
      labels: labels,
      under: %{
        "welcome" => under.(welcome_mac, t, welcome_bytes),
        "proof" => under.(proof_mac, t, proof_bytes),
        "ready" => under.(ready_mac, t, ready_bytes),
        "replaced" => under.(elem(replaced, 1), t, "")
      },
      refused_mac: refused_mac,
      proof_covers: tuple_size(proof_said),
      window_arity: tuple_size(elem(proof_said, 2)),
      # Ready covers the server's window, and nothing else.
      ready_window_arity: tuple_size(ready_said)
    }
  end

  describe "the model and the code say the same" do
    test "revision, labels, and the arity of T, every frame and what each proof covers" do
      code = code_facts()

      # Every mode the model runs in that isn't a control.
      for flags <- [
            [],
            ["TLS"],
            ["TLS", "NOVERIFY"],
            ["CHECKSERVER"],
            ["ROTATE"],
            ["TLS", "IDENTITY"]
          ] do
        model = model_facts(flags)
        where = "handshake.spthy with #{inspect(flags)}"

        assert model.hello_revision == "'#{code.revision}'",
               "#{where}: the hello says revision #{model.hello_revision}, the code #{code.revision}. " <>
                 @update

        assert model.transcript_revision == "'#{code.transcript_revision}'",
               "#{where}: T starts with #{model.transcript_revision}, the code's with #{code.transcript_revision}. " <>
                 @update

        assert model.transcript_arity == code.transcript_arity,
               "#{where}: T has #{model.transcript_arity} items, the code's #{code.transcript_arity}. " <>
                 @update

        assert model.transcript_has_binding, "#{where}: T must end with the binding"

        for {tag, n} <- code.arity do
          assert model.arity[tag] == n,
                 "#{where}: the #{tag} frame has #{model.arity[tag]} items, the code's #{n}. " <>
                   @update
        end

        for label <- MapSet.union(model.all_labels, code.labels) do
          assert label in model.all_labels,
                 "label #{label} is in handshake.ex but not in #{where}. " <> @update

          assert label in code.labels,
                 "label #{label} is in #{where} but not in handshake.ex. " <> @update
        end

        for {tag, label} <- code.under do
          assert label == [model.labels[tag]],
                 "#{where}: #{tag} is proven under #{model.labels[tag]}, the code's under #{inspect(label)}. " <>
                   @update
        end

        assert model.labels["refused"] == "refused" and model.refused_covers == "'replaced'",
               "#{where}: the refusal's proof covers T and \"replaced\" under refused. " <>
                 @update

        assert model.labels["replaced"] == "replaced" and model.replaced_covers == "'empty'",
               "#{where}: the live :replaced proof covers T and \"\" under replaced. " <> @update

        assert model.proof_covers == code.proof_covers,
               "#{where}: the client's proof covers #{model.proof_covers} items, the code's #{code.proof_covers}. " <>
                 @update

        assert model.ready_covers == "ws" and
                 MapSet.subset?(model.ready_carries, MapSet.new(["ws", "<$wsn, $wsb>"])),
               "#{where}: ready carries the server's window and its proof covers it, as the " <>
                 "code's does. " <> @update

        # T holds the versions the client said, the versions the server
        # said and the pick, in that order, and they are what the welcome
        # carries (transcript/7, and welcomed/2).
        assert model.transcript_versions == ["vc", "vs", "v"],
               "#{where}: T holds #{inspect(model.transcript_versions)} where the code's holds " <>
                 "the client's versions, the server's and the pick. " <> @update

        assert Enum.sort(model.welcome_versions) == [["'v1'", "vs"], ["'v2'", "vs"]],
               "#{where}: a welcome carries the pick and the server's versions. " <> @update

        assert model.window_arity == code.window_arity and
                 model.window_arity == code.ready_window_arity,
               "#{where}: a window has #{model.window_arity} items, the code's #{code.window_arity}. " <>
                 @update
      end

      # The refusal's proof, checked under the label the model gives it,
      # over T and "replaced" (code_facts got it from server/4).
      assert is_binary(code.refused_mac) and byte_size(code.refused_mac) == 32
    end

    test "the client says :here once it has ready, and the server registers only on reading it" do
      # The model: C_ready puts 'here' on the wire with
      # ClientHere, and S_here reads it before ServerRegistered (over
      # TCP from the attacker, who hands a server every frame it reads).
      # With the control's flag it does not (tls-nohere must fail).
      for flags <- [[], ["TLS"], ["TLS", "IDENTITY"]] do
        model = @model |> File.read!() |> preprocess(flags)

        assert [_] =
                 Regex.scan(
                   ~r/ClientHere\(C, T\) \]->\s*\[ CUp\(b, C, k, T\), C2S\(b, 'here'\) \]/,
                   model
                 ),
               @update

        assert [_] =
                 Regex.scan(
                   ~r/rule S_here:\s*\[ SArriving\(b, S, k, T\), (C2S\(b, 'here'\)|In\('here'\)) \]\s*--\[ ServerRegistered\(S, T\) \]->/,
                   model
                 ),
               @update
      end

      control = @model |> File.read!() |> preprocess(["TLS", "NOHERE"])
      assert control =~ ~r/rule S_here:\s*\[ SArriving\(b, S, k, T\) \]\s*--\[ ServerRegistered/

      # The code: the frame is the bare atom. That it is a client's first
      # frame, and that a server registers on reading it and no sooner, is
      # test/peer_core_test.exs "arriving" on the
      # core and test/arriving_test.exs against real listeners.
      assert Hermetic.Test.Wire.here() == :here
    end

    test "the model's revision is the code's, and the hand-written peer's" do
      model = model_facts([])
      code = code_facts()
      assert model.hello_revision == "'#{code.revision}'", @update
      assert Hermetic.Test.Wire.revision() == code.revision, @update

      assert File.read!(@vectors) |> JSON.decode!() |> Map.fetch!("revision") == code.revision,
             @update
    end
  end

  # ------------------------------------------------- attacks, against the code

  # A server by hand, speaking version 1 alone: reads the hello, welcomes
  # it under `secret` (nil for none) and `t_of` (how it makes T), then
  # does `then`. `pick:` and `versions:` say what its welcome says, where
  # a test wants a server that lies.
  defp by_hand_server(secret, opts \\ []) do
    t_of =
      Keyword.get(opts, :transcript, fn name, cv, sv, v, cn, sn, b ->
        Spec.transcript(5, name, cv, sv, v, cn, sn, b)
      end)

    then = Keyword.get(opts, :then, fn _t, _transport, _secret -> :ok end)

    fn transport ->
      {:ok, frame} = Transport.recv(transport, 2_000)
      {:hello, 5, name, cversions, cnonce} = :erlang.binary_to_term(frame)
      cversions = Spec.unpack(cversions)
      sversions = Keyword.get(opts, :versions, [1])
      version = Keyword.get(opts, :pick, 1)
      snonce = :crypto.strong_rand_bytes(32)
      binding = Transport.binding(transport)
      t = t_of.(name, cversions, sversions, version, cnonce, snonce, binding)
      hello = :erlang.term_to_binary(%{site: "hq"})

      welcome =
        {:welcome, version, Spec.pack(sversions), hello, snonce,
         Spec.mac(secret, "server", t, hello)}

      :ok = Transport.send(transport, :erlang.term_to_binary(welcome))

      then.(
        Spec.transcript(5, name, cversions, sversions, version, cnonce, snonce, binding),
        transport,
        secret
      )
    end
  end

  # A client by hand, speaking `versions`: says hello, reads the welcome,
  # and sends what `prove.(t, bytes)` gives as {mac, bytes} for its proof.
  defp by_hand_client(prove, window \\ {1_000, 16_777_216}, versions \\ [1]) do
    fn transport ->
      cnonce = :crypto.strong_rand_bytes(32)

      :ok =
        Transport.send(
          transport,
          :erlang.term_to_binary({:hello, 5, "demo", Spec.pack(versions), cnonce})
        )

      {:ok, frame} = Transport.recv(transport, 2_000)
      {:welcome, version, sversions, _hello, snonce, _mac} = :erlang.binary_to_term(frame)

      t =
        Spec.transcript(
          5,
          "demo",
          versions,
          Spec.unpack(sversions),
          version,
          cnonce,
          snonce,
          Transport.binding(transport)
        )

      bytes = :erlang.term_to_binary({%{id: "c"}, "run", window})
      {mac, sent} = prove.(t, bytes)
      :ok = Transport.send(transport, :erlang.term_to_binary({:proof, mac, sent}))
      Transport.recv(transport, 2_000)
    end
  end

  defp proof_then_answer(answer) do
    fn t, transport, secret ->
      {:ok, frame} = Transport.recv(transport, 2_000)
      {:proof, _mac, _bytes} = :erlang.binary_to_term(frame)
      :ok = Transport.send(transport, :erlang.term_to_binary(answer.(t, secret)))
    end
  end

  describe "tcp-conflate: a proof under one label passes for no other frame" do
    test "a ready, or a refusal, proven under the welcome's label is refused" do
      ready = :erlang.term_to_binary({1_000, 16_777_216})

      for {answer, refused} <- [
            {fn t, s -> {:ready, ready, Spec.mac(s, "server", t, ready)} end, :server_not_proven},
            {fn t, s -> {:refused, :replaced, Spec.mac(s, "server", t, "replaced")} end,
             {:refused_before_proof, :replaced}},
            {fn t, s -> {:refused, :replaced, Spec.mac(s, "replaced", t, "replaced")} end,
             {:refused_before_proof, :replaced}}
          ] do
        {{client, _}, _} =
          pair(
            <<>>,
            real_client(%{id: "c"}, secret: @secret),
            by_hand_server(@secret, then: proof_then_answer(answer))
          )

        assert client == {:error, refused}
      end

      # The same server, under the right labels, is believed.
      {{client, _}, _} =
        pair(
          <<>>,
          real_client(%{id: "c"}, secret: @secret),
          by_hand_server(@secret,
            then:
              proof_then_answer(fn t, s -> {:ready, ready, Spec.mac(s, "ready", t, ready)} end)
          )
        )

      assert {:ok, %{window: {1_000, 16_777_216}}} = client
    end
  end

  describe "tcp-windowout: each window is under its sender's proof" do
    test "a window changed after the client proved it is refused by the server" do
      {{_, server}, _} =
        pair(
          <<>>,
          by_hand_client(
            fn t, bytes ->
              changed = :erlang.term_to_binary({%{id: "c"}, "run", {1_000_000, 16_777_216}})
              {Spec.mac(@secret, "client", t, bytes), changed}
            end,
            {10, 1_000}
          ),
          real_server(%{site: "hq"}, secret: @secret)
        )

      assert {:refuse, {:refused, :not_allowed}, :not_allowed} = server
    end

    test "a window changed after the server proved it is refused by the client" do
      proven = :erlang.term_to_binary({10, 1_000})
      changed = :erlang.term_to_binary({1_000_000, 16_777_216})

      {{client, _}, _} =
        pair(
          <<>>,
          real_client(%{id: "c"}, secret: @secret),
          by_hand_server(@secret,
            then:
              proof_then_answer(fn t, s -> {:ready, changed, Spec.mac(s, "ready", t, proven)} end)
          )
        )

      assert client == {:error, :server_not_proven}
    end
  end

  describe "tcp-revout: the revision is in T" do
    test "a welcome proven over a transcript of another revision, or of none, is refused" do
      revision2 = fn name, cv, sv, v, cn, sn, b ->
        Spec.canonical({name, cv, sv, v, cn, sn, b})
      end

      revision4 = fn name, cv, sv, v, cn, sn, b ->
        Spec.transcript(4, name, cv, sv, v, cn, sn, b)
      end

      for other <- [revision2, revision4] do
        {{client, _}, _} =
          pair(
            <<>>,
            real_client(%{id: "c"}, secret: @secret),
            by_hand_server(@secret, transcript: other)
          )

        assert client == {:error, :server_not_proven}
      end

      # The same server by hand, with revision 5's T, is believed.
      {{_client, _}, frames} =
        pair(
          <<>>,
          real_client(%{id: "c"}, secret: @secret),
          by_hand_server(@secret)
        )

      assert [{:hello, 5, _, _, _}, {:proof, _, _}] = frames.client
    end
  end

  describe "tcp-versout: the versions and the pick are in T (no downgrade)" do
    # The real client and the real server, both speaking versions 1 and
    # 2, with someone between them who holds no secret and rewrites
    # frames as they pass, to make the two speak 1.
    defp in_the_middle(secret, rewrite) do
      opts = if secret, do: [secret: secret], else: []

      through = fn t ->
        to = t.socket.to
        owner = self()
        relay = spawn(fn -> relay(Process.monitor(owner), to, rewrite) end)
        %{t | socket: %{t.socket | to: relay}}
      end

      {results, _frames} =
        pair(
          <<>>,
          fn t ->
            Handshake.client(
              through.(t),
              [connect_timeout: 1_000, protocol: "demo", versions: [1, 2]] ++ opts,
              %{id: "c"},
              "run"
            )
          end,
          fn t ->
            Handshake.server(
              through.(t),
              [protocol: "demo", versions: [1, 2]] ++ opts,
              %{site: "hq"},
              callbacks(:ok)
            )
          end
        )

      results
    end

    # Passes each frame on, rewritten, for as long as the side it sends
    # for is there.
    defp relay(owner, to, rewrite) do
      receive do
        {:scripted, ref, bytes} ->
          frame = bytes |> :erlang.binary_to_term() |> rewrite.() |> :erlang.term_to_binary()
          Kernel.send(to, {:scripted, ref, frame})
          relay(owner, to, rewrite)

        {:DOWN, ^owner, :process, _, _} ->
          :ok
      end
    end

    defp older_hello({:hello, 5, name, _versions, nonce}),
      do: {:hello, 5, name, Spec.pack([1]), nonce}

    defp older_hello(other), do: other

    defp older_welcome({:welcome, _version, _versions, hello, nonce, mac}),
      do: {:welcome, 1, Spec.pack([1]), hello, nonce, mac}

    defp older_welcome(other), do: other

    test "no_downgrade_server: a hello with the newest version taken out fails the server's proof" do
      # The server picked 1 from the list it was shown, and proved a T
      # that holds that list: not the T of the client, which said [1, 2].
      assert {{:error, :server_not_proven}, _} = in_the_middle(@secret, &older_hello/1)
    end

    test "no_downgrade: a welcome whose pick and list were changed fails its proof" do
      assert {{:error, :server_not_proven}, _} = in_the_middle(@secret, &older_welcome/1)

      # And both at once, so that each side sees a consistent story.
      assert {{:error, :server_not_proven}, _} =
               in_the_middle(@secret, &(&1 |> older_hello() |> older_welcome()))
    end

    test "untouched, the same two speak the newest" do
      assert {{:ok, %{version: 2}}, {:ok, %{version: 2}}} = in_the_middle(@secret, & &1)
    end

    test "the control's attack is real where nothing is proven: with no secret, the link is what keeps the versions" do
      # No secret: every proof is nil, and the same rewriting gets both
      # sides to version 1. So with `identity:` or `anyone: true` and no
      # secret, what stands between the versions and someone in the
      # middle is TLS (the model's tls-identity mode, identity_no_downgrade).
      assert {{:ok, %{version: 1}}, {:ok, %{version: 1}}} =
               in_the_middle(nil, &(&1 |> older_hello() |> older_welcome()))

      # Half of it is caught even then: the client works the pick out
      # again from the two lists it has.
      assert {{:error, :wrong_version}, _} = in_the_middle(nil, &older_hello/1)
    end

    test "a server that holds the secret and picks an older version than it could is not believed" do
      {{client, _}, _} =
        pair(
          <<>>,
          real_client(%{id: "c"}, secret: @secret, versions: [1, 2]),
          by_hand_server(@secret, versions: [1, 2], pick: 1)
        )

      assert client == {:error, :wrong_version}

      # Nor one that picks a version the client never said.
      {{client, _}, _} =
        pair(
          <<>>,
          real_client(%{id: "c"}, secret: @secret, versions: [1, 2]),
          by_hand_server(@secret, versions: [1, 2, 3], pick: 3)
        )

      assert client == {:error, :wrong_version}
    end
  end

  describe "tcp-rotate and tls-rotate: secret lists" do
    test "rotation_old_secret_harmless (an attack): an old secret leaked, still in a client's list, passes as the server" do
      # The real server has moved on to @new; the client still lists
      # @old. Whoever has @old answers the client's dial.
      {{_client, _}, frames} =
        pair(
          <<>>,
          real_client(%{id: "secret id"}, secret: [@new, @old]),
          by_hand_server(@old)
        )

      assert [{:hello, 5, _, _, _}, {:proof, mac, bytes}] = frames.client
      assert {%{id: "secret id"}, _, _} = :erlang.binary_to_term(bytes)
      assert is_binary(mac)
    end

    test "rotation_old_secret_cannot_stop (an attack): and stops that client for good" do
      {{client, _}, _} =
        pair(
          <<>>,
          real_client(%{id: "c"}, secret: [@new, @old]),
          by_hand_server(@old,
            then:
              proof_then_answer(fn t, s ->
                {:refused, :replaced, Spec.mac(s, "refused", t, "replaced")}
              end)
          )
        )

      assert client == {:error, {:refused, :replaced}}

      # Once the client drops the old secret, the same server gets nowhere.
      {{client, _}, frames} =
        pair(
          <<>>,
          real_client(%{id: "c"}, secret: [@new]),
          by_hand_server(@old)
        )

      assert client == {:error, :server_not_proven}
      assert [{:hello, 5, _, _, _}] = frames.client
    end

    test "rotation_proof_agreement: a server takes a proof under its first secret only" do
      # The rest of a server's list is never used: a client that proves
      # with @old is refused by a server with [@new, @old].
      server_with = fn secrets -> real_server(%{site: "hq"}, secret: secrets) end

      for {secret, verdict} <- [{@new, :ok}, {@old, :refuse}] do
        {{_, server}, _} =
          pair(
            <<>>,
            by_hand_client(fn t, bytes ->
              {Spec.mac(secret, "client", t, bytes), bytes}
            end),
            server_with.([@new, @old])
          )

        assert elem(server, 0) == verdict
      end
    end

    test "rotation_welcome_agreement: a client with [new, old] takes the server's new proof" do
      {{client, server}, _} =
        pair(
          <<>>,
          real_client(%{id: "c"}, secret: [@old, @new]),
          real_server(%{site: "hq"}, secret: [@new, @old])
        )

      assert {:ok, %{secret: 1}} = client
      assert {:ok, %{secret: 0}} = server
    end
  end

  describe "tls-identity: what mutual TLS gives with no secret" do
    setup do
      authority = Hermetic.Authority.new("model")

      %{
        authority: authority,
        hq: Hermetic.Authority.issue(authority, "hq", :server),
        shop: Hermetic.Authority.issue(authority, "shop")
      }
    end

    defp identity_listen(opts) do
      Hermetic.listen(
        opts ++
          [
            protocol: "greeting",
            handler: Hermetic.Test.Greeter,
            transport: :tls,
            ip: "127.0.0.1",
            port: 0,
            hello: %{site: "here"},
            authenticate: fn _hello, identity -> {:ok, identity.name, %{tier: :paid}} end
          ]
      )
    end

    defp identity_up?(listener, opts) do
      {:ok, peer} =
        Hermetic.connect(
          [
            protocol: "greeting",
            transport: :tls,
            host: "127.0.0.1",
            port: Hermetic.address(listener),
            hello: %{id: "c"}
          ] ++ opts
        )

      peer_ref = Hermetic.watch(peer)

      up =
        receive do
          {:hermetic, ^peer_ref, :up} -> true
        after
          1_500 -> false
        end

      GenServer.stop(peer)
      up
    end

    test "identity_proof_agreement (control tls-identity-noclientcert): a client with no certificate gets nowhere",
         context do
      {:ok, listener} = identity_listen(identity: context.hq)
      assert identity_up?(listener, identity: context.shop)
      # No certificate, no secret, talking to whoever answers: TLS refuses it.
      refute identity_up?(listener, anyone: true)
      refute identity_up?(listener, anyone: true, socket: [verify: :verify_none])
      GenServer.stop(listener)
    end

    test "identity_welcome_agreement (control tls-identity-norole): a client's certificate is no server's",
         context do
      # A server showing a certificate the same root issued, through
      # socket: (identity: would refuse it at start), with no secret.
      # The client takes it only when it was issued for the server role.
      as_server = fn identity ->
        identity_listen(
          socket: [
            certs_keys: [%{cert: identity.certificate, key: {:ECPrivateKey, identity.key}}],
            verify: :verify_peer,
            fail_if_no_peer_cert: true,
            cacerts: [context.authority.certificate]
          ],
          authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
        )
      end

      {:ok, impostor} = as_server.(Hermetic.Authority.issue(context.authority, "hq", :client))
      refute identity_up?(impostor, identity: context.shop)
      GenServer.stop(impostor)

      {:ok, real} = as_server.(context.hq)
      assert identity_up?(real, identity: context.shop)
      GenServer.stop(real)
    end
  end
end
