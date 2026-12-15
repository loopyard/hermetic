defmodule Hermetic.Contract do
  @moduledoc """
  What two peers may say to each other: the seal.

  A contract is shared, unchanged, by both sides. It names the messages,
  the fields of each in order, which side may send it, and for a call the
  replies it may get. Anything not described here is refused before your
  code sees it. A cast both sides send, such as data along a tunnel, is
  `from: :either`; a call always has one asker.

      defmodule Relay.Protocol do
        use Hermetic.Contract

        call :grant, [host: {:string, max: 253}, key: {:binary, max: 64}],
          from: :client,
          reply: [granted: [grant: {:binary, max: 4096}], refused: []]

        cast :revoke, [host: {:string, max: 253}], from: :server
      end

  A message is a tuple of its name and its fields in order,
  `{:grant, host, key}`, or the bare name when it has none. Replies are
  the same: `{:granted, grant}` or `:refused`.

  Each contract module gets a type for its messages, `message/0`, and one
  for each call's replies, `<call>_reply/0` (`Relay.Protocol.grant_reply()`
  is `{:granted, binary()} | :refused`), for a handler's `@spec`.
  `name/1`, `messages/1`, `shape/1` and `fingerprint/1` read a contract.

  ## Field types

    * `:string`: UTF-8 text (`max:` bytes, default 65,536)
    * `:binary`: any bytes (`max:` bytes, default 65,536)
    * `:integer` (`min:`, `max:`), `:float`, `:boolean`
    * `{:one_of, [values]}`: one of these atoms, integers or strings
    * `{:list, type}` (`max:` items, default 1,000)
    * `{:map, [field: type]}`: a map with exactly these atom keys
    * `{:map_of, key_type, value_type}`: a map of any keys of one type to
      values of another (`max:` entries, default 1,000), as
      `{:map_of, key, value, max: n}`
    * `{:tuple, [types]}`: a tuple of these, in order
    * `:plain`: data with no fixed shape, as JSON has: strings, numbers,
      booleans, nil, and lists and string-keyed maps of them (`max:` items
      in all, default 10,000; at most 16 deep). For reports and facts that
      one side only shows or stores.
    * `{:optional, type}`: the type, or `nil`

  Process ids, references, ports and functions are never a type, so they
  never get through.

  ## The hello

  Each side says something when it connects (`hello:` in
  `Hermetic.connect/1` and `Hermetic.listen/1`): who it is, where it runs.
  A contract can describe it, and should:

      hello [machine: {:string, max: 64}, region: {:optional, {:string, max: 32}}],
        from: :client

  A described hello is a map with only those keys (an optional one may be
  left out), checked before `authenticate:` sees it. A contract that
  describes no hello takes only `%{}`. With a `secret:`, the server
  proves itself first and its hello goes with that proof; the client's
  hello goes only to a server that has proven itself. Each is decoded only
  once its sender has. Secrets do not belong in a hello: see `secret:` in
  `Hermetic.listen/1`.

  ## What a contract is

  A contract is its name, its pins and its shape: every message, field,
  type, size and reply, and the hellos. Two contracts with the same name,
  pins and shape are the same contract, wherever they were compiled. There
  are no version numbers.

  The name is the module's (`"Relay.Protocol"`), unless `name:` says
  otherwise: give the old name when you rename or move the module, so
  peers built before the rename still know it. `pins:` are values the
  contract stands for but never sends, such as the unit an amount is in:

      use Hermetic.Contract, pins: [amount: :cents]

  When peers connect, each sends a fingerprint, a hash of all of it. The
  same fingerprint is the same contract, and that is all the handshake
  carries. When they differ, each sends its shape, once the other side
  has proven itself (with a `secret:`), and they speak the messages both
  describe exactly alike. Sending one the other side doesn't share is
  `{:error, :not_shared}`, said at once: it never left. Different names,
  different pins, or nothing in common, and they refuse each other
  (`:wrong_contract`, `:contract_mismatch`).

  So a contract can grow while old peers are still out there: add a
  message, and old and new share the rest. Change a message and it is no
  longer shared until both sides have the change. A shape can't show
  meaning: if a field keeps its shape and changes what it means, rename
  it (`amount` to `amount_cents`), or change a pin, or the contract's
  name, so the change shows.
  """

  @kinds [:call, :cast]
  @roles [:client, :server]

  @typedoc "A side of a connection."
  @type role :: :client | :server

  @typedoc "A field type as a contract writes it (see Field types)."
  @type declared_type ::
          :string
          | :binary
          | :integer
          | :float
          | :boolean
          | :plain
          | {:string | :binary | :integer | :float | :boolean | :plain, keyword(integer())}
          | {:one_of, nonempty_list(term())}
          | {:list, declared_type()}
          | {:list, declared_type(), keyword(integer())}
          | {:map, keyword(declared_type())}
          | {:map_of, declared_type(), declared_type()}
          | {:map_of, declared_type(), declared_type(), keyword(integer())}
          | {:tuple, nonempty_list(declared_type())}
          | {:optional, declared_type()}

  @typedoc """
  A field type as `type!/3` leaves it: every type with its options (sorted,
  defaults left out), maps' fields sorted, `one_of` values deduplicated and
  sorted by their canonical bytes. What `Hermetic.Codec.valid?/2` checks
  against.
  """
  @type field_type ::
          {:string | :binary | :integer | :float | :boolean | :plain, options()}
          | {:one_of, nonempty_list(term())}
          | {:list, field_type(), options()}
          | {:map, fields()}
          | {:map_of, field_type(), field_type(), options()}
          | {:tuple, nonempty_list(field_type())}
          | {:optional, field_type()}

  @typedoc "A type's options, such as `max:`, sorted."
  @type options :: [{atom(), integer()}]

  @typedoc "A message's, reply's or hello's fields, in order."
  @type fields :: [{atom(), field_type()}]

  @typedoc """
  What a contract is, as a peer is sent it: `"name"`, and 16-byte digests
  under `"pins"`, `"hello"`, and `"messages"` (a map of each message's name
  to its digest).
  """
  @type shape :: %{
          optional(String.t()) => String.t() | binary() | %{optional(String.t()) => binary()}
        }

  @typedoc "How two contracts compare (`diff/2`)."
  @type diff :: %{
          same?: boolean(),
          shared: [String.t()],
          changed: [String.t()],
          only_left: [String.t()],
          only_right: [String.t()]
        }

  defmacro __using__(opts) do
    at = [file: __CALLER__.file, line: __CALLER__.line]

    quote do
      if Module.has_attribute?(__MODULE__, :hermetic_opts),
        do:
          raise(
            CompileError,
            [description: "#{inspect(__MODULE__)}: use Hermetic.Contract once per module"] ++
              unquote(at)
          )

      import Hermetic.Contract, only: [call: 2, call: 3, cast: 2, cast: 3, hello: 2]
      Module.register_attribute(__MODULE__, :hermetic_messages, accumulate: true)
      Module.register_attribute(__MODULE__, :hermetic_hellos, accumulate: true)
      @hermetic_opts unquote(opts)
      @hermetic_at unquote(at)
      @before_compile Hermetic.Contract
    end
  end

  @doc "A message that is answered: `reply:` lists what may come back."
  defmacro call(name, fields, opts \\ []) do
    at = [file: __CALLER__.file, line: __CALLER__.line]

    quote do
      @hermetic_messages {{:call, unquote(name), unquote(fields), unquote(opts)}, unquote(at)}
    end
  end

  @doc "A message that is not answered."
  defmacro cast(name, fields, opts \\ []) do
    at = [file: __CALLER__.file, line: __CALLER__.line]

    quote do
      @hermetic_messages {{:cast, unquote(name), unquote(fields), unquote(opts)}, unquote(at)}
    end
  end

  @doc "What one side says when it connects: `from: :client` or `from: :server`."
  defmacro hello(fields, opts) do
    at = [file: __CALLER__.file, line: __CALLER__.line]

    case Keyword.keys(opts) -- [:from] do
      [] ->
        :ok

      extra ->
        raise CompileError, [description: "hello takes only from:, not #{inspect(extra)}"] ++ at
    end

    unless Keyword.has_key?(opts, :from),
      do: raise(CompileError, [description: "hello needs from: :client or from: :server"] ++ at)

    quote do
      @hermetic_hellos {unquote(Keyword.fetch!(opts, :from)), unquote(fields), unquote(at)}
    end
  end

  defmacro __before_compile__(env) do
    at = Module.get_attribute(env.module, :hermetic_at)
    # Whatever is wrong with the contract as a whole is reported at its
    # `use Hermetic.Contract`, and with no stack trace into this module.
    at!(at, fn -> compile(env) end)
  end

  defp compile(env) do
    opts = Module.get_attribute(env.module, :hermetic_opts)

    if Keyword.has_key?(opts, :version),
      do:
        raise(CompileError,
          description:
            "#{inspect(env.module)}: a contract has no version: it is its name, pins and " <>
              "shape. For one that means something new, change a name or a pin"
        )

    case Keyword.keys(opts) -- [:name, :pins] do
      [] ->
        :ok

      unknown ->
        raise CompileError,
          description:
            "#{inspect(env.module)}: use Hermetic.Contract takes name: and pins:, " <>
              "not #{Enum.map_join(unknown, ", ", &"#{&1}:")}"
    end

    name =
      case Keyword.get(opts, :name, env.module) do
        name when is_atom(name) and name not in [nil, true, false] ->
          name |> Atom.to_string() |> String.replace_prefix("Elixir.", "")

        name when is_binary(name) and name != "" ->
          name

        other ->
          raise CompileError, description: "#{inspect(env.module)}: name: #{inspect(other)}"
      end

    # Pins as a keyword list mean the same in any order, at any depth.
    pins = opts |> Keyword.get(:pins, []) |> sorted_keywords(env.module)

    unless Hermetic.Codec.plain?(pins),
      do:
        raise(CompileError,
          description: "#{inspect(env.module)}: pins must be plain data, got #{inspect(pins)}"
        )

    declared = env.module |> Module.get_attribute(:hermetic_messages) |> Enum.reverse()

    # Each message's own mistakes are reported at its own line.
    messages =
      Enum.map(declared, fn {decl, at} -> at!(at, fn -> message!(env.module, decl) end) end)

    Enum.reduce(Enum.zip(messages, declared), %{}, fn {%{name: name}, {_, at}}, seen ->
      case seen do
        %{^name => first} ->
          description =
            "#{inspect(env.module)}: #{name} is declared twice (first on line #{first})"

          reraise CompileError, [description: description] ++ at, []

        _ ->
          Map.put(seen, name, at[:line])
      end
    end)

    by_name = Map.new(messages, &{&1.name, &1})
    hellos = hellos!(env.module, Module.get_attribute(env.module, :hermetic_hellos))

    shape =
      try do
        shape(name, pins, messages, hellos)
      rescue
        ArgumentError ->
          reraise CompileError,
                  [description: "#{inspect(env.module)}: pins must be plain data"],
                  __STACKTRACE__
      end

    # A peer whose contract differs is sent this in the handshake, which
    # caps frames at max_hello (64 KB) until both sides are proven.
    size = byte_size(:erlang.term_to_binary(shape))

    if size > 48_000,
      do:
        raise(CompileError,
          description:
            "#{inspect(env.module)}: its shape is #{size} bytes, more than the 48,000 a " <>
              "handshake carries (each message costs about 30 bytes plus its name); " <>
              "split it into smaller contracts"
        )

    quote do
      unquote(types(messages))

      @doc false
      def __hermetic__(:name), do: unquote(name)
      def __hermetic__(:pins), do: unquote(Macro.escape(pins))
      def __hermetic__(:messages), do: unquote(Macro.escape(by_name))
      def __hermetic__(:shape), do: unquote(Macro.escape(shape))
      def __hermetic__(:fingerprint), do: unquote(fingerprint(shape))
      def __hermetic__(:hello), do: unquote(Macro.escape(hellos))
    end
  end

  # Types for the contract's own docs and for Dialyzer: `message`, every
  # message as the caller writes it, and `<call>_reply` for each call.
  # Typespecs can't take an atom as a parameter, so there is no
  # `reply(name)`: each call gets a type of its own instead. Types only:
  # nothing here reaches the shape or the wire.
  defp types(messages) do
    message =
      union(
        for(%{name: name, fields: fields} <- messages, do: tuple(name, fields)),
        quote(do: none())
      )

    replies =
      for %{kind: :call, name: name, replies: replies} <- messages do
        type = {:"#{name}_reply", [], []}
        spec = union(for({reply, fields} <- Enum.sort(replies), do: tuple(reply, fields)), nil)

        quote do
          @typedoc unquote("What a `#{inspect(name)}` call may be answered with.")
          @type unquote(type) :: unquote(spec)
        end
      end

    quote do
      @typedoc """
      A message of this contract, as you send it: a tuple of its name and
      its fields in order, or the bare name when it has none.
      """
      @type message :: unquote(message)
      unquote_splicing(replies)
    end
  end

  defp tuple(name, []), do: name
  defp tuple(name, fields), do: {:{}, [], [name | for({_, type} <- fields, do: typespec(type))]}

  defp union([], empty), do: empty

  defp union(specs, _empty),
    do: specs |> Enum.uniq() |> Enum.reverse() |> Enum.reduce(&{:|, [], [&1, &2]})

  defp typespec({:string, _}), do: quote(do: String.t())
  defp typespec({:binary, _}), do: quote(do: binary())
  defp typespec({:float, _}), do: quote(do: float())
  defp typespec({:boolean, _}), do: quote(do: boolean())
  defp typespec({:plain, _}), do: quote(do: term())

  defp typespec({:integer, opts}) do
    case {Keyword.get(opts, :min), Keyword.get(opts, :max)} do
      {min, max} when is_integer(min) and is_integer(max) and min >= 0 -> {:.., [], [min, max]}
      _ -> quote(do: integer())
    end
  end

  defp typespec({:one_of, values}) do
    values
    |> Enum.map(fn
      v when is_atom(v) or (is_integer(v) and v >= 0) -> v
      v when is_integer(v) -> quote(do: integer())
      v when is_binary(v) -> quote(do: String.t())
      _ -> quote(do: term())
    end)
    |> union(nil)
  end

  defp typespec({:list, type, _}), do: [typespec(type)]
  defp typespec({:map, fields}), do: {:%{}, [], for({k, t} <- fields, do: {k, typespec(t)})}

  defp typespec({:map_of, key, value, _}),
    do: quote(do: %{optional(unquote(typespec(key))) => unquote(typespec(value))})

  defp typespec({:tuple, types}), do: {:{}, [], Enum.map(types, &typespec/1)}
  defp typespec({:optional, type}), do: quote(do: unquote(typespec(type)) | nil)

  # Keyword lists are sorted wherever they are (in a map, a tuple or a
  # list too). A key given twice is refused: sorted, `[a: 1, a: 2]` and
  # `[a: 2, a: 1]` would digest alike, though they mean different things.
  # An improper list is left as it is, for `plain?` to refuse.
  defp sorted_keywords([_ | _] = list, module) do
    cond do
      List.improper?(list) -> list
      Keyword.keyword?(list) -> sorted_keyword_list(list, module)
      true -> Enum.map(list, &sorted_keywords(&1, module))
    end
  end

  defp sorted_keywords(%{} = map, module) when not is_struct(map) do
    sorted =
      Map.new(map, fn {k, v} -> {sorted_keywords(k, module), sorted_keywords(v, module)} end)

    # Two keys that differ only in a keyword list's order are one key.
    if map_size(sorted) != map_size(map),
      do:
        raise(CompileError,
          description: "#{inspect(module)}: two keys of #{inspect(map)} in pins are the same"
        )

    sorted
  end

  defp sorted_keywords(tuple, module) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&sorted_keywords(&1, module)) |> List.to_tuple()

  defp sorted_keywords(other, _module), do: other

  defp sorted_keyword_list(list, module) do
    keys = Keyword.keys(list)

    if keys != Enum.uniq(keys),
      do:
        raise(CompileError,
          description: "#{inspect(module)}: a pin named twice in #{inspect(list)}"
        )

    list |> Enum.map(fn {k, v} -> {k, sorted_keywords(v, module)} end) |> Enum.sort()
  end

  defp hellos!(module, declared) do
    declared = Enum.reverse(declared)

    for {from, _, at} <- declared, from not in @roles do
      raise CompileError,
            [description: "#{inspect(module)}: hello needs from: :client or from: :server"] ++ at
    end

    for role <- @roles, into: %{} do
      case for({^role, fields, at} <- declared, do: {fields, at}) do
        [] ->
          {role, nil}

        # A hello is a map: its fields' order means nothing.
        [{fields, at}] ->
          {role, at!(at, fn -> module |> fields!(:hello, fields) |> Enum.sort() end)}

        [_, {_, at} | _] ->
          raise CompileError, [description: "#{inspect(module)}: two hellos from #{role}"] ++ at
      end
    end
  end

  # Runs `fun`, and puts a compile error it raises at `at`, the line of
  # the declaration it is about. Raised with no stack trace: what is
  # wrong is in the contract, not in Hermetic.
  defp at!(at, fun) do
    fun.()
  rescue
    error in CompileError ->
      error = if error.file, do: error, else: %{error | file: at[:file], line: at[:line]}
      reraise error, []
  end

  @typedoc """
  A message as `messages/1` gives it: its kind, its name, which side sends
  it (`:client`, `:server`, or `:either` for a cast both send), its fields
  in order, and for a call the replies it may get, each with its fields
  (`nil` for a cast).
  """
  @type message_info :: %{
          kind: :call | :cast,
          name: atom(),
          from: role() | :either,
          fields: fields(),
          replies: %{atom() => fields()} | nil
        }

  @doc """
  The contract's name, as peers know it: the module's, or `name:`.

      iex> Hermetic.Contract.name(Relay.Protocol)
      "Relay.Protocol"
  """
  @spec name(module()) :: String.t()
  def name(contract), do: contract.__hermetic__(:name)

  @doc """
  Every message `contract` describes, by name: its kind, which side sends
  it, its fields in order, and a call's replies. Field types are as
  `type!/3` leaves them, with their options sorted and defaults left out.

      iex> Hermetic.Contract.messages(Relay.Protocol).grant
      %{kind: :call, name: :grant, from: :client,
        fields: [host: {:string, [max: 253]}, key: {:binary, [max: 64]}],
        replies: %{granted: [grant: {:binary, [max: 4096]}], refused: []}}

      iex> Hermetic.Contract.messages(Relay.Protocol).revoke.from
      :server
  """
  @spec messages(module()) :: %{atom() => message_info()}
  def messages(contract), do: contract.__hermetic__(:messages)

  @doc """
  What `contract` is, as a peer is sent it: its name, and a digest of its
  pins, its hellos and each message. A digest is a hash of the exact
  canonical bytes, so `1` and `1.0`, or an atom and a tuple, never pass
  for each other. Each message costs about 30 bytes plus its name, under
  a cap of 48,000 bytes for the whole shape.

  It is what `diff/2` and `shared/2` compare. Keep the shape of a contract
  that is in production, and a test can `diff/2` a change against it.
  """
  @spec shape(module()) :: shape()
  def shape(contract), do: contract.__hermetic__(:shape)

  @doc false
  # The shape (shape/1) made from its parts, as a contract module is
  # compiled: each digest a hash of the exact canonical bytes
  # (Hermetic.Canonical).
  @spec shape(String.t(), term(), [Hermetic.Codec.entry()], %{role() => fields() | nil}) ::
          shape()
  def shape(name, pins, messages, hellos) do
    %{
      "name" => name,
      "pins" => digest(pins),
      "hello" => digest(hellos),
      "messages" => Map.new(messages, &{Atom.to_string(&1.name), digest(Map.delete(&1, :name))})
    }
  end

  defp digest(term),
    do: :crypto.hash(:sha256, Hermetic.Canonical.encode(term)) |> binary_part(0, 16)

  @doc """
  How two contracts (modules, or shapes as `shape/1` gives them) compare, by message name: `:shared` alike in both, `:changed` in
  both but described differently, and `:only_left` and `:only_right`.
  `:same?` is whether the names, pins and hellos match: without the first
  two they share nothing, and a changed hello can refuse peers built
  before it. For a test that a change still shares what peers already in
  production use (see docs/evolving.md).

      iex> Hermetic.Contract.diff(Relay.Protocol, Relay.Protocol)
      %{same?: true, shared: ["grant", "revoke"], changed: [], only_left: [], only_right: []}
  """
  @spec diff(module() | shape(), module() | shape()) :: diff()
  def diff(left, right) do
    left = if is_atom(left), do: left.__hermetic__(:shape), else: left
    right = if is_atom(right), do: right.__hermetic__(:shape), else: right
    {l, r} = {left["messages"], right["messages"]}
    names = fn m -> m |> Map.keys() |> Enum.sort() end

    %{
      same?:
        left["name"] === right["name"] and left["pins"] === right["pins"] and
          left["hello"] === right["hello"],
      shared: for(n <- names.(l), Map.get(r, n) === l[n], do: n),
      changed: for(n <- names.(l), Map.has_key?(r, n), r[n] !== l[n], do: n),
      only_left: for(n <- names.(l), not Map.has_key?(r, n), do: n),
      only_right: for(n <- names.(r), not Map.has_key?(l, n), do: n)
    }
  end

  @doc """
  A short hash of a contract's shape, given the contract module or its
  shape. Peers send it when they connect: the same fingerprint is the
  same contract.

      iex> Hermetic.Contract.fingerprint(Relay.Protocol) ==
      ...>   Hermetic.Contract.fingerprint(Hermetic.Contract.shape(Relay.Protocol))
      true
  """
  @spec fingerprint(module() | shape()) :: String.t()
  def fingerprint(contract) when is_atom(contract), do: contract.__hermetic__(:fingerprint)

  def fingerprint(shape) do
    :crypto.hash(:sha256, Hermetic.Canonical.encode(shape))
    |> binary_part(0, 12)
    |> Base.url_encode64(padding: false)
  end

  @doc """
  What `contract` and a peer whose shape is `theirs` can say to each
  other: the names of the messages both describe exactly alike. Refused
  when the names or pins differ, or nothing is shared.

      iex> Hermetic.Contract.shared(Relay.Protocol, Hermetic.Contract.shape(Relay.Protocol))
      {:ok, MapSet.new([:grant, :revoke])}
  """
  @spec shared(module(), term()) ::
          {:ok, MapSet.t(atom())} | {:error, :contract_mismatch | :wrong_contract}
  def shared(contract, theirs) do
    %{"name" => my_name, "pins" => my_pins, "messages" => my_messages} =
      contract.__hermetic__(:shape)

    case theirs do
      %{"name" => ^my_name, "pins" => ^my_pins, "messages" => messages} when is_map(messages) ->
        shared =
          for {name, definition} <- my_messages,
              Map.get(messages, name) === definition,
              into: MapSet.new(),
              do: String.to_existing_atom(name)

        if MapSet.size(shared) == 0, do: {:error, :contract_mismatch}, else: {:ok, shared}

      %{"name" => name} when name != my_name ->
        {:error, :wrong_contract}

      _ ->
        {:error, :contract_mismatch}
    end
  end

  @doc false
  @spec message!(module(), {atom(), term(), list(), keyword()}) :: Hermetic.Codec.entry()
  def message!(module, {kind, name, fields, opts})
      when kind in @kinds and is_atom(name) and name not in [nil, true, false] do
    allowed = if kind == :call, do: [:from, :reply], else: [:from]

    case Keyword.keys(opts) -- allowed do
      [] ->
        :ok

      extra ->
        raise CompileError,
          description:
            "#{inspect(module)}: #{kind} #{name} takes #{inspect(allowed)}, not #{inspect(extra)}"
    end

    from = Keyword.get(opts, :from)

    unless from in @roles or (from == :either and kind == :cast),
      do:
        raise(CompileError,
          description:
            "#{inspect(module)}: #{name} needs from: :client or from: :server " <>
              "(or, for a cast, :either)"
        )

    replies =
      case kind do
        :call ->
          declared = Keyword.get(opts, :reply, [])

          Enum.each(declared, fn
            {reply, _} when is_atom(reply) and reply not in [nil, true, false] ->
              :ok

            other ->
              raise CompileError,
                description: "#{inspect(module)}: #{name}: #{inspect(other)} is not reply: fields"
          end)

          unique!(module, name, "reply", Enum.map(declared, &elem(&1, 0)))

          Map.new(declared, fn {reply, reply_fields} ->
            {reply, fields!(module, reply, reply_fields)}
          end)

        :cast ->
          nil
      end

    if kind == :call and replies == %{},
      do: raise(CompileError, description: "#{inspect(module)}: call #{name} needs reply: [...]")

    %{kind: kind, name: name, from: from, fields: fields!(module, name, fields), replies: replies}
  end

  def message!(module, {kind, name, _fields, _opts}),
    do:
      raise(CompileError,
        description: "#{inspect(module)}: #{kind} #{inspect(name)}: a message is named by an atom"
      )

  defp unique!(module, name, what, names) do
    case names -- Enum.uniq(names) do
      [] ->
        :ok

      [twice | _] ->
        raise CompileError,
          description: "#{inspect(module)}: #{name}: #{what} #{inspect(twice)} is given twice"
    end
  end

  defp fields!(module, name, fields) when is_list(fields) do
    unique!(module, name, "field", for({field, _} <- fields, do: field))

    Enum.map(fields, fn
      {field, type} when is_atom(field) ->
        {field, type!(module, name, type)}

      other ->
        raise CompileError,
          description: "#{inspect(module)}: #{name}: #{inspect(other)} is not field: type"
    end)
  end

  @scalars [:string, :binary, :integer, :float, :boolean]

  # The options each type takes. Any other is a compile error, so a typo
  # (`maxx:`) can't quietly leave a field unbounded.
  @options %{
    string: [:max],
    binary: [:max],
    integer: [:min, :max],
    float: [],
    boolean: [],
    list: [:max],
    map_of: [:max],
    plain: [:max]
  }

  @doc false
  @spec type!(module(), atom(), declared_type()) :: field_type()
  def type!(_module, _name, type) when type in @scalars, do: {type, []}
  def type!(_module, _name, :plain), do: {:plain, []}

  def type!(module, name, {:plain, opts}) when is_list(opts),
    do: {:plain, options!(module, name, :plain, opts)}

  def type!(module, name, {:map_of, key, value}),
    do: type!(module, name, {:map_of, key, value, []})

  def type!(module, name, {:map_of, key, value, opts}) when is_list(opts),
    do:
      {:map_of, type!(module, name, key), type!(module, name, value),
       options!(module, name, :map_of, opts)}

  def type!(module, name, {:tuple, types}) when is_list(types) and types != [],
    do: {:tuple, Enum.map(types, &type!(module, name, &1))}

  def type!(module, name, {type, opts}) when type in @scalars and is_list(opts),
    do: {type, options!(module, name, type, opts)}

  # A set: its order, or a value written twice, means nothing. Sorted by
  # its canonical bytes, an order in which no two values tie (term order
  # has 1 == 1.0, which would leave them as written).
  def type!(module, name, {:one_of, values}) when is_list(values) and values != [] do
    sorted =
      values |> Enum.uniq() |> Enum.sort_by(&Hermetic.Canonical.encode/1)

    {:one_of, sorted}
  rescue
    ArgumentError ->
      reraise CompileError,
              [
                description:
                  "#{inspect(module)}: #{inspect(name)}: one_of values must be plain data, " <>
                    "got #{inspect(values)}"
              ],
              __STACKTRACE__
  end

  def type!(module, name, {:list, type}), do: {:list, type!(module, name, type), []}

  def type!(module, name, {:list, type, opts}) when is_list(opts),
    do: {:list, type!(module, name, type), options!(module, name, :list, opts)}

  # A map's fields are named, so their order means nothing: sorted, the
  # same map written in another order is the same type.
  def type!(module, name, {:map, fields}),
    do: {:map, module |> fields!(name, fields) |> Enum.sort()}

  def type!(module, name, {:optional, type}), do: {:optional, type!(module, name, type)}

  def type!(module, name, type),
    do:
      raise(CompileError,
        description: "#{inspect(module)}: #{name}: #{inspect(type)} is not a type Hermetic knows"
      )

  defp options!(module, name, type, opts) do
    Enum.each(opts, fn
      {key, value} when is_atom(key) and is_integer(value) ->
        unless key in @options[type], do: bad_option!(module, name, type, {key, value})

      other ->
        bad_option!(module, name, type, other)
    end)

    unique!(module, name, "option", Keyword.keys(opts))

    # A size is never negative, and a range holds something: `max: -1`
    # on a list would otherwise be a bound that the empty list passes.
    if type != :integer and Keyword.get(opts, :max, 0) < 0,
      do: bad_option!(module, name, type, {:max, opts[:max]})

    if type == :integer and is_integer(opts[:min]) and is_integer(opts[:max]) and
         opts[:min] > opts[:max],
       do: bad_option!(module, name, type, {:min, opts[:min]})

    defaults = Map.get(Hermetic.Codec.defaults(), type, [])

    # Sorted, so the same options written in another order are the same
    # type, in the shape and on the wire; and a default written out is
    # left out, so it is the same type as one that leaves it.
    opts |> Enum.reject(&(&1 in defaults)) |> Enum.sort()
  end

  @spec bad_option!(module(), atom(), atom(), term()) :: no_return()
  defp bad_option!(module, name, type, option),
    do:
      raise(CompileError,
        description:
          "#{inspect(module)}: #{name}: #{inspect(option)} is not an option of " <>
            "#{type} (it takes #{inspect(@options[type])}, as integers)"
      )
end
