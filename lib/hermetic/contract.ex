defmodule Hermetic.Contract do
  @moduledoc """
  What two peers may say to each other: the seal.

  A contract is shared, unchanged, by both sides. It names the messages,
  the fields of each in order, which side may send it, and for a call the
  replies it may get. Anything not described here is refused before your
  code sees it. A cast both sides send, such as data along a tunnel, is
  `from: :either`; a call always has one asker.

      defmodule Relay.Protocol do
        use Hermetic.Contract, name: :relay, version: 1

        call :grant, [host: {:string, max: 253}, key: {:binary, max: 64}],
          from: :client,
          reply: [granted: [grant: {:binary, max: 4096}], refused: []]

        cast :revoke, [host: {:string, max: 253}], from: :server
      end

  A message is a tuple of its name and its fields in order,
  `{:grant, host, key}`, or the bare name when it has none. Replies are
  the same: `{:granted, grant}` or `:refused`.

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
  describes no hello takes only `%{}`. With a `secret:`, a hello is sent
  only to a side that has proven it holds the secret, and decoded only
  once its sender has. Secrets do not belong in a hello: see `secret:` in
  `Hermetic.listen/1`.

  ## Versions and fingerprints

  A contract module is one version. A new field is a new version, in a new
  module; a version once used is never changed. Peers say which versions
  they speak when they connect, and use the highest both share. Each
  version goes with its fingerprint, a hash of everything the contract
  says: if the two sides were built from different copies of the same
  version, they refuse each other (`:contract_mismatch`).
  """

  @kinds [:call, :cast]
  @roles [:client, :server]

  defmacro __using__(opts) do
    quote do
      import Hermetic.Contract, only: [call: 2, call: 3, cast: 2, cast: 3, hello: 2]
      Module.register_attribute(__MODULE__, :hermetic_messages, accumulate: true)
      Module.register_attribute(__MODULE__, :hermetic_hellos, accumulate: true)
      @hermetic_name Keyword.fetch!(unquote(opts), :name)
      @hermetic_version Keyword.fetch!(unquote(opts), :version)
      @before_compile Hermetic.Contract
    end
  end

  @doc "A message that is answered: `reply:` lists what may come back."
  defmacro call(name, fields, opts \\ []) do
    quote do
      @hermetic_messages {:call, unquote(name), unquote(fields), unquote(opts)}
    end
  end

  @doc "A message that is not answered."
  defmacro cast(name, fields, opts \\ []) do
    quote do
      @hermetic_messages {:cast, unquote(name), unquote(fields), unquote(opts)}
    end
  end

  @doc "What one side says when it connects: `from: :client` or `from: :server`."
  defmacro hello(fields, opts) do
    quote do
      @hermetic_hellos {unquote(Keyword.fetch!(opts, :from)), unquote(fields)}
    end
  end

  defmacro __before_compile__(env) do
    name = Module.get_attribute(env.module, :hermetic_name)
    version = Module.get_attribute(env.module, :hermetic_version)

    unless is_atom(name) and is_integer(version) and version >= 0,
      do:
        raise(CompileError,
          description: "#{inspect(env.module)}: name must be an atom and version an integer"
        )

    messages =
      env.module
      |> Module.get_attribute(:hermetic_messages)
      |> Enum.reverse()
      |> Enum.map(&message!(env.module, &1))

    duplicate = messages |> Enum.frequencies_by(& &1.name) |> Enum.find(fn {_, n} -> n > 1 end)

    if duplicate,
      do:
        raise(CompileError,
          description: "#{inspect(env.module)}: #{elem(duplicate, 0)} is declared twice"
        )

    by_name = Map.new(messages, &{&1.name, &1})
    hellos = hellos!(env.module, Module.get_attribute(env.module, :hermetic_hellos))
    fingerprint = fingerprint(name, version, messages, hellos)

    quote do
      @doc false
      def __hermetic__(:name), do: unquote(name)
      def __hermetic__(:version), do: unquote(version)
      def __hermetic__(:messages), do: unquote(Macro.escape(by_name))
      def __hermetic__(:fingerprint), do: unquote(fingerprint)
      def __hermetic__(:hello), do: unquote(Macro.escape(hellos))
    end
  end

  defp hellos!(module, declared) do
    for {from, _} <- declared, from not in @roles do
      raise CompileError,
        description: "#{inspect(module)}: hello needs from: :client or from: :server"
    end

    for role <- @roles, into: %{} do
      case for({^role, fields} <- declared, do: fields) do
        [] -> {role, nil}
        [fields] -> {role, fields!(module, :hello, fields)}
        _ -> raise CompileError, description: "#{inspect(module)}: two hellos from #{role}"
      end
    end
  end

  @doc """
  A short hash of everything a contract says. Peers send it with each
  version they speak; two copies of version 3 that differ in any field,
  type, size or reply have different fingerprints, and are refused at
  connect instead of failing strangely later.
  """
  def fingerprint(name, version, messages, hellos \\ %{client: nil, server: nil}) do
    term = {name, version, Enum.sort_by(messages, & &1.name), hellos.client, hellos.server}

    :crypto.hash(:sha256, Hermetic.Canonical.encode(term))
    |> binary_part(0, 12)
    |> Base.url_encode64(padding: false)
  end

  @doc false
  def message!(module, {kind, name, fields, opts}) when kind in @kinds and is_atom(name) do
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
          opts
          |> Keyword.get(:reply, [])
          |> Enum.map(fn {reply, reply_fields} ->
            {reply, fields!(module, reply, reply_fields)}
          end)
          |> Map.new()

        :cast ->
          nil
      end

    if kind == :call and replies == %{},
      do: raise(CompileError, description: "#{inspect(module)}: call #{name} needs reply: [...]")

    %{kind: kind, name: name, from: from, fields: fields!(module, name, fields), replies: replies}
  end

  defp fields!(module, name, fields) when is_list(fields) do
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

  def type!(_module, _name, {:one_of, values} = type) when is_list(values) and values != [],
    do: type

  def type!(module, name, {:list, type}), do: {:list, type!(module, name, type), []}

  def type!(module, name, {:list, type, opts}) when is_list(opts),
    do: {:list, type!(module, name, type), options!(module, name, :list, opts)}

  def type!(module, name, {:map, fields}), do: {:map, fields!(module, name, fields)}
  def type!(module, name, {:optional, type}), do: {:optional, type!(module, name, type)}

  def type!(module, name, type),
    do:
      raise(CompileError,
        description: "#{inspect(module)}: #{name}: #{inspect(type)} is not a type Hermetic knows"
      )

  defp options!(module, name, type, opts) do
    for {key, value} <- opts do
      unless key in @options[type] and is_integer(value),
        do:
          raise(CompileError,
            description:
              "#{inspect(module)}: #{name}: #{inspect({key, value})} is not an option of " <>
                "#{type} (it takes #{inspect(@options[type])}, as integers)"
          )
    end

    opts
  end
end
