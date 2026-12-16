defmodule Hermetic.OptionsTest do
  @moduledoc """
  One schema of options (`Hermetic.Options`), checked in the caller before
  anything is started, with every default resolved in one place.
  """
  use ExUnit.Case, async: true

  alias Hermetic.Options
  alias Hermetic.Test.Greeter

  @secret String.duplicate("s", 32)

  defp client(opts),
    do:
      opts ++
        [
          protocol: "greeting",
          transport: :tcp,
          host: "127.0.0.1",
          port: 1,
          hello: %{id: "x"},
          secret: @secret
        ]

  defp listener(opts),
    do:
      opts ++
        [
          protocol: "greeting",
          handler: Greeter,
          transport: :tcp,
          hello: %{site: "here"},
          secret: @secret
        ]

  describe "a mistake raises in the caller, before anything starts" do
    test "a misspelled option, naming it and what was meant" do
      {:links, before} = Process.info(self(), :links)

      error =
        assert_raise ArgumentError, fn -> Hermetic.connect(client(secert: @secret)) end

      assert error.message =~ "secert:"
      assert error.message =~ "did you mean secret:?"
      refute error.message =~ @secret
      # Nothing was started: nothing new is linked to the caller.
      assert Process.info(self(), :links) == {:links, before}

      assert_raise ArgumentError, ~r/max_peer:.*max_peers:/, fn ->
        Hermetic.listen(listener(max_peer: 10))
      end
    end

    test "an option of the other side's, and Hermetic's own" do
      assert_raise ArgumentError, "max_peers: is not an option of a client", fn ->
        Hermetic.connect(client(max_peers: 1))
      end

      assert_raise ArgumentError, "backoff_ms: is not an option of a listener", fn ->
        Hermetic.listen(listener(backoff_ms: {1, 2}))
      end

      for internal <- [role: :server, listener: self()] do
        assert_raise ArgumentError, ~r/unknown option/, fn ->
          Hermetic.connect(client([internal]))
        end
      end
    end

    test "a name an option had before says what it is now" do
      for {old, new, value} <- [
            {:heartbeat, :heartbeat_ms, 100},
            {:call_timeout, :call_handler_timeout, 100},
            {:unencrypted, :network_encrypts, :network_encrypts},
            {:contract, :protocol, Greeter},
            {:router, :handler, Greeter}
          ] do
        assert_raise ArgumentError, ~r/#{old}:.*#{new}:/, fn ->
          Hermetic.connect(client([{old, value}]))
        end
      end
    end

    test "no protocol, or one that is not a name" do
      assert_raise ArgumentError, "missing option protocol:", fn ->
        Hermetic.connect(Keyword.delete(client([]), :protocol))
      end

      assert_raise ArgumentError, "missing option protocol:", fn ->
        Hermetic.listen(Keyword.delete(listener([]), :protocol))
      end

      for bad <- ["", String.duplicate("x", 256), 7, true, {:a, :b}] do
        assert_raise ArgumentError, ~r/^protocol: must be a string of 1 to 255 bytes/, fn ->
          Hermetic.connect(client(protocol: bad))
        end
      end
    end

    test "versions that are not a short list of different positive integers" do
      too_many = Enum.to_list(1..33)

      for bad <- [[], 1, [0], [-1], [1, 1], ["1"], [1.0], [2_147_483_648], [1 | 2], too_many] do
        error =
          assert_raise ArgumentError, fn -> Hermetic.listen(listener(versions: bad)) end

        assert error.message =~ "versions: must be a list of 1 to 32 different positive integers"
      end
    end

    test "a handler that is no module, or has neither callback" do
      assert_raise ArgumentError, ~r/^handler: must be a module/, fn ->
        Hermetic.listen(listener(handler: Hermetic.No.Such.Module))
      end

      assert_raise ArgumentError, ~r/^handler: must be a module/, fn ->
        Hermetic.listen(listener(handler: "Greeter"))
      end

      error = assert_raise ArgumentError, fn -> Hermetic.listen(listener(handler: Enum)) end
      assert error.message =~ "Enum has neither handle_call/2 nor handle_cast/2"
      assert error.message =~ "Hermetic.Handler"
    end

    test "a hello that is not a map of plain data" do
      for bad <- [%{pid: self()}, %URI{}, %{f: fn -> :ok end}] do
        assert_raise ArgumentError, ~r/^hello: must be a map of plain data/, fn ->
          Hermetic.connect(client(hello: bad))
        end
      end

      assert_raise ArgumentError, ~r/^hello: must be a map/, fn ->
        Hermetic.connect(client(hello: [id: "x"]))
      end
    end

    test "a timeout of :infinity, on any option" do
      for key <- Options.keys(:client) ++ Options.keys(:listener),
          match?({:ms, _}, Options.spec(key).check) do
        start =
          if key in Options.keys(:client),
            do: fn -> Hermetic.connect(client([{key, :infinity}])) end,
            else: fn -> Hermetic.listen(listener([{key, :infinity}])) end

        assert_raise ArgumentError, ~r/#{key}:.*:infinity/, start
      end
    end
  end

  describe "every default, resolved" do
    test "as the schema says, and derived from the options they follow" do
      o = Options.validate!(client([]), :client)
      assert o.max_frame_bytes == 1_048_576
      assert o.max_cast_bytes == 16 * 1_048_576
      assert o.max_send_queue_bytes == 8 * 1_048_576
      assert o.send_timeout == o.dead_after_ms

      big =
        Options.validate!(
          client(max_frame_bytes: 96 * 1_048_576, heartbeat_ms: 3_000, dead_after_ms: 9_000),
          :client
        )

      assert big.max_cast_bytes == 96 * 1_048_576
      assert big.max_send_queue_bytes == 96 * 1_048_576
      assert big.send_timeout == 9_000

      l = Options.validate!(listener(max_peers: 10, max_handshakes: 50), :listener)
      assert l.max_handshakes == 10
      assert l.port == 0

      for key <- Map.keys(Map.from_struct(o)), do: refute(match?({:derived, _}, Map.get(o, key)))
    end

    test "what is said has one form: a name as text, versions smallest first" do
      o = Options.validate!(client([]), :client)
      assert o.protocol == "greeting"
      assert o.versions == [1]
      assert o.handler == nil

      o = Options.validate!(client(protocol: Coffee.Protocol, versions: [3, 1, 2]), :client)
      assert o.protocol == "Coffee.Protocol"
      assert o.versions == [1, 2, 3]
      assert Options.validate!(client(protocol: :coffee), :client).protocol == "coffee"
    end
  end

  # A default is said in one place: the schema (and, for a link used on
  # its own, Hermetic.Transport.Options, which the schema takes it from).
  test "no module but the schema reads an option with a default of its own" do
    lib = Path.expand("../lib", __DIR__)

    exempt =
      ~w(options.ex transport/options.ex)
      |> Enum.map(&Path.join([lib, "hermetic", &1]))

    keys =
      Enum.map_join(
        Options.keys(:client) ++ Options.keys(:listener) ++ [:role, :listener],
        "|",
        &Atom.to_string/1
      )

    defaulted =
      ~r/Keyword\.(get|get_lazy|pop)\(\s*[^,()]+,\s*:(#{keys})\b\s*,|\[:(#{keys})\]\s*\|\|/

    found =
      for file <- Path.wildcard(Path.join(lib, "**/*.ex")),
          file not in exempt,
          {line, n} <- Enum.with_index(File.read!(file) |> String.split("\n"), 1),
          Regex.match?(defaulted, line),
          do: "#{Path.relative_to(file, lib)}:#{n}: #{String.trim(line)}"

    assert found == []
  end

  test "the limits table in docs/operations.md and the schema agree on every key and default" do
    table =
      Path.expand("../docs/operations.md", __DIR__)
      |> File.read!()
      |> String.split("\n")
      |> Enum.flat_map(fn line ->
        case Regex.run(~r/^\| `([a-z_]+)` \| ([^|]+) \|/, line) do
          [_, key, default] -> [{String.to_atom(key), String.trim(default)}]
          nil -> []
        end
      end)

    assert Enum.sort(Keyword.keys(table)) == Enum.sort(Options.limits())

    for {key, default} <- table,
        do: assert(default == Options.default_text(key), "#{key}: the table says #{default}")
  end
end
