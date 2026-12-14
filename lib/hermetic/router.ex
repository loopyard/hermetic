defmodule Hermetic.Router do
  @moduledoc """
  Which function answers each message, on one side.

      defmodule Mothership.Relays do
        use Hermetic.Router, contract: Relay.Protocol, role: :server

        call :grant, Grants, :issue
      end

  The function gets the message's fields as arguments, in contract order
  (`Grants.issue(host, key)`). With `peer: true` it also gets the peer
  last (`Grants.issue(host, key, peer)`), a map with its `:id`, `:hello`,
  `:assigns` and `:pid`. A call's function returns one of the call's replies; a cast's
  return is ignored.

  Checked when it compiles: every message the other side may send has a
  route, every route is to a message the other side may send, and every
  function exists with a usable arity.
  """

  @typedoc """
  The peer a handler routed with `peer: true` gets: its id (from
  `authenticate:` on a server), the other side's hello, this side's
  `assigns:`, and the peer's pid.
  """
  @type peer :: %{id: term(), hello: map() | nil, assigns: term(), pid: pid()}

  defmacro __using__(opts) do
    quote do
      import Hermetic.Router, only: [call: 3, call: 4, cast: 3, cast: 4]
      Module.register_attribute(__MODULE__, :hermetic_routes, accumulate: true)
      @hermetic_contract Keyword.fetch!(unquote(opts), :contract)
      @hermetic_role Keyword.fetch!(unquote(opts), :role)
      @before_compile Hermetic.Router
      @after_compile Hermetic.Router
    end
  end

  defmacro call(name, module, function, opts \\ []) do
    quote do:
            @hermetic_routes(
              {:call, unquote(name), {unquote(module), unquote(function), unquote(opts)}}
            )
  end

  defmacro cast(name, module, function, opts \\ []) do
    quote do:
            @hermetic_routes(
              {:cast, unquote(name), {unquote(module), unquote(function), unquote(opts)}}
            )
  end

  defmacro __before_compile__(env) do
    contract = Module.get_attribute(env.module, :hermetic_contract)
    role = Module.get_attribute(env.module, :hermetic_role)
    routes = env.module |> Module.get_attribute(:hermetic_routes) |> Enum.reverse()

    unless role in [:client, :server],
      do:
        raise(CompileError,
          description: "#{inspect(env.module)}: role must be :client or :server"
        )

    Code.ensure_compiled!(contract)
    messages = contract.__hermetic__(:messages)
    other = if role == :server, do: :client, else: :server

    for {kind, name, _route} <- routes do
      case messages do
        %{^name => %{kind: ^kind, from: from}} when from in [other, :either] ->
          :ok

        %{^name => %{kind: ^kind}} ->
          raise CompileError,
            description:
              "#{inspect(env.module)}: #{name} is sent by the #{role}, so the #{role} does not route it"

        %{^name => %{kind: actual}} ->
          raise CompileError,
            description:
              "#{inspect(env.module)}: #{name} is a #{actual} in the contract, not a #{kind}"

        _ ->
          raise CompileError,
            description: "#{inspect(env.module)}: #{inspect(contract)} has no message #{name}"
      end
    end

    routed = MapSet.new(routes, fn {_, name, _} -> name end)

    missing =
      for {name, %{from: from}} <- messages,
          from in [other, :either],
          not MapSet.member?(routed, name),
          do: name

    if missing != [],
      do:
        raise(CompileError,
          description: "#{inspect(env.module)}: no route for #{Enum.join(missing, ", ")}"
        )

    twice = routes |> Enum.frequencies_by(&elem(&1, 1)) |> Enum.find(fn {_, n} -> n > 1 end)

    if twice,
      do:
        raise(CompileError,
          description: "#{inspect(env.module)}: #{elem(twice, 0)} is routed twice"
        )

    table =
      Map.new(routes, fn {_kind, name, {mod, fun, opts}} ->
        {name, {mod, fun, Keyword.get(opts, :peer, false)}}
      end)

    quote do
      @doc false
      def __hermetic_route__(name), do: Map.fetch(unquote(Macro.escape(table)), name)
      @doc false
      def __hermetic_contract__, do: unquote(contract)
      @doc false
      def __hermetic_role__, do: unquote(role)
    end
  end

  @doc false
  @spec __after_compile__(Macro.Env.t(), binary()) :: list()
  def __after_compile__(env, _bytecode) do
    contract = Module.get_attribute(env.module, :hermetic_contract)
    messages = contract.__hermetic__(:messages)

    for {_kind, name, {mod, fun, opts}} <- Module.get_attribute(env.module, :hermetic_routes) do
      arity = length(messages[name].fields) + if(Keyword.get(opts, :peer, false), do: 1, else: 0)

      case Code.ensure_compiled(mod) do
        {:module, ^mod} ->
          unless function_exported?(mod, fun, arity),
            do:
              raise(CompileError,
                description:
                  "#{inspect(env.module)}: #{name} routes to #{inspect(mod)}.#{fun}/#{arity}, which does not exist"
              )

        _ ->
          raise CompileError,
            description:
              "#{inspect(env.module)}: #{name} routes to #{inspect(mod)}, which does not exist"
      end
    end
  end

  @doc false
  @spec dispatch(module(), atom(), [term()], peer()) :: term()
  def dispatch(router, name, args, peer) do
    {:ok, {mod, fun, with_peer}} = router.__hermetic_route__(name)
    if with_peer, do: apply(mod, fun, args ++ [peer]), else: apply(mod, fun, args)
  end
end
