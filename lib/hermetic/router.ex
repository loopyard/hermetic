defmodule Hermetic.Router do
  # Why a router and not a behaviour with handle_call/handle_cast?
  #
  # * Every message this side may be sent has exactly one handler, checked
  #   against the contract when the router compiles. Clauses of a
  #   `handle_call/2` can't be counted: one left out is a
  #   FunctionClauseError in production, the first time a peer sends it.
  # * A handler is a plain function of the message's fields, in contract
  #   order (`Grants.issue(host, key)`), in whatever module owns that work.
  #   It is called and tested like any other function; nothing in it knows
  #   about Hermetic, and no one module has to hold every message.
  # * Each route carries its own options (`peer: true`), so only the
  #   handlers that need the peer take it.
  #
  # The router depends on its contract at compile time (the checks above
  # need it) and on its handlers only at run time: editing a handler never
  # recompiles the router. That a handler function exists is checked once
  # the handlers are compiled (`@after_verify`).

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

  Checked when it compiles, as an error at the line it is about: every
  message the other side may send has exactly one route, and every route
  is to a message the other side may send. The router depends on its
  handler modules only at run time, so editing a handler does not
  recompile the router; once they are compiled, a route to a function
  that doesn't exist, or not with the arity the message needs, is a
  warning at its line (an error under `--warnings-as-errors`).
  """

  @typedoc """
  The peer a handler routed with `peer: true` gets: its id (from
  `authenticate:` on a server), the other side's hello, this side's
  `assigns:`, and the peer's pid.
  """
  @type peer :: %{id: term(), hello: map() | nil, assigns: term(), pid: pid()}

  defmacro __using__(opts) do
    at = {__CALLER__.file, __CALLER__.line}

    quote do
      import Hermetic.Router, only: [call: 3, call: 4, cast: 3, cast: 4]
      Module.register_attribute(__MODULE__, :hermetic_routes, accumulate: true)
      @hermetic_contract Keyword.fetch!(unquote(opts), :contract)
      @hermetic_role Keyword.fetch!(unquote(opts), :role)
      @hermetic_at unquote(Macro.escape(at))
      @before_compile Hermetic.Router
      @after_verify Hermetic.Router
    end
  end

  @doc "Routes the call `name` to `module.function`."
  defmacro call(name, module, function, opts \\ []),
    do: route(:call, name, module, function, opts, __CALLER__)

  @doc "Routes the cast `name` to `module.function`."
  defmacro cast(name, module, function, opts \\ []),
    do: route(:cast, name, module, function, opts, __CALLER__)

  defp route(kind, name, module, function, opts, caller) do
    # Expanded as if inside a function, so the handler is a run-time
    # dependency of the router, not a compile-time one (as Phoenix's
    # router does with plugs).
    module = Macro.expand_literals(module, %{caller | function: {:__hermetic_route__, 1}})
    at = [file: caller.file, line: caller.line]

    unless is_atom(name) and name not in [nil, true, false],
      do: error!(at, "#{kind} #{Macro.to_string(name)}: a message is named by an atom")

    unless is_atom(module) and module not in [nil, true, false],
      do: error!(at, "#{name} routes to #{Macro.to_string(module)}, which is not a module name")

    unless is_atom(function) and function not in [nil, true, false],
      do:
        error!(at, "#{name} routes to #{Macro.to_string(function)}, which is not a function name")

    peer =
      case opts do
        [] ->
          false

        [peer: peer] when is_boolean(peer) ->
          peer

        _ ->
          error!(
            at,
            "#{name}: a route takes only peer: true or false, not #{Macro.to_string(opts)}"
          )
      end

    route = {kind, name, module, function, peer, caller.file, caller.line}

    quote do
      @hermetic_routes unquote(Macro.escape(route))
    end
  end

  defmacro __before_compile__(env) do
    contract = Module.get_attribute(env.module, :hermetic_contract)
    role = Module.get_attribute(env.module, :hermetic_role)
    {file, line} = Module.get_attribute(env.module, :hermetic_at)
    use_at = [file: file, line: line]
    routes = env.module |> Module.get_attribute(:hermetic_routes) |> Enum.reverse()

    unless role in [:client, :server],
      do: error!(use_at, "#{inspect(env.module)}: role must be :client or :server")

    unless match?({:module, _}, Code.ensure_compiled(contract)) and
             function_exported?(contract, :__hermetic__, 1),
           do: error!(use_at, "#{inspect(env.module)}: #{inspect(contract)} is not a contract")

    messages = Hermetic.Contract.messages(contract)
    other = if role == :server, do: :client, else: :server

    Enum.reduce(routes, %{}, fn {kind, name, _mod, _fun, _peer, file, line}, seen ->
      at = [file: file, line: line]

      case messages do
        %{^name => %{kind: ^kind, from: from}} when from in [other, :either] ->
          :ok

        %{^name => %{kind: ^kind}} ->
          error!(at, "#{name} is sent by the #{role}, so the #{role} does not route it")

        %{^name => %{kind: actual}} ->
          error!(at, "#{name} is a #{actual} in the contract, not a #{kind}")

        _ ->
          error!(at, "#{inspect(contract)} has no message #{name}")
      end

      case seen do
        %{^name => first} -> error!(at, "#{name} is routed twice (first on line #{first})")
        _ -> Map.put(seen, name, line)
      end
    end)

    routed = MapSet.new(routes, &elem(&1, 1))

    missing =
      for {name, %{from: from}} <- Enum.sort(messages),
          from in [other, :either],
          not MapSet.member?(routed, name),
          do: name

    if missing != [],
      do: error!(use_at, "#{inspect(env.module)}: no route for #{Enum.join(missing, ", ")}")

    table = Map.new(routes, fn {_, name, mod, fun, peer, _, _} -> {name, {mod, fun, peer}} end)

    # What `__after_verify__/1` checks, once the handlers are compiled.
    checks =
      for {_, name, mod, fun, peer, file, line} <- routes do
        {name, mod, fun, length(messages[name].fields) + if(peer, do: 1, else: 0), file, line}
      end

    quote do
      @doc false
      def __hermetic_route__(name), do: Map.fetch(unquote(Macro.escape(table)), name)
      @doc false
      def __hermetic_contract__, do: unquote(contract)
      @doc false
      def __hermetic_role__, do: unquote(role)
      @doc false
      def __hermetic_checks__, do: unquote(Macro.escape(checks))
    end
  end

  # A handler is a run-time dependency, so it is checked here: after the
  # router and every module it calls are compiled, and again whenever one
  # of them changes. A warning, not an error: Elixir runs this hook in a
  # process linked to whoever compiles, so raising here would take down
  # the caller of `Code.compile_string/2` or an IEx shell. CI compiles with
  # `--warnings-as-errors`, which makes it fail the build.
  @doc false
  @spec __after_verify__(module()) :: :ok
  def __after_verify__(router) do
    for {name, mod, fun, arity, file, line} <- router.__hermetic_checks__() do
      cond do
        not match?({:module, _}, Code.ensure_compiled(mod)) ->
          IO.warn("#{name} routes to #{inspect(mod)}, which does not exist",
            file: file,
            line: line
          )

        not function_exported?(mod, fun, arity) ->
          IO.warn(
            "#{name} routes to #{inspect(mod)}.#{fun}/#{arity}, which does not exist",
            file: file,
            line: line
          )

        true ->
          :ok
      end
    end

    :ok
  end

  # A compile error at the route's own line, with no stack trace into this
  # module: what is wrong is in the caller's code, not here.
  @spec error!(keyword(), String.t()) :: no_return()
  defp error!(at, description),
    do: reraise(CompileError, [description: description] ++ at, [])

  @doc false
  @spec dispatch(module(), atom(), [term()], peer()) :: term()
  def dispatch(router, name, args, peer) do
    {:ok, {mod, fun, with_peer}} = router.__hermetic_route__(name)
    if with_peer, do: apply(mod, fun, args ++ [peer]), else: apply(mod, fun, args)
  end
end
