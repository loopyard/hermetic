%% Both endpoints run in one VM. Use the memory transport for this example.
-module(tether_ping).
-behaviour(supervisor).
-behaviour('Elixir.Tether.Handler').
-export([init/1, handle_call/2, run/0]).

-define(TETHER, 'Elixir.Tether').

init([]) ->
    Common = [{protocol, <<"ping">>}, {versions, [1]},
              {transport, memory}, {address, make_ref()}, {anyone, true}],
    Listener = 'Elixir.Tether.Listener':child_spec([{handler, ?MODULE} | Common]),
    Client = 'Elixir.Tether.Client':child_spec([{name, ping_client} | Common]),
    {ok, {#{strategy => rest_for_one}, [Listener, Client]}}.

handle_call({ping, N}, #{version := 1}) when is_integer(N) ->
    {pong, N}.

run() ->
    {ok, Sup} = supervisor:start_link(?MODULE, []),
    try
        Ref = ?TETHER:watch(ping_client),
        try
            receive
                {tether, Ref, up} -> ?TETHER:call(ping_client, {ping, 42}, 1000)
            after 5000 ->
                {error, connect_timeout}
            end
        after
            ?TETHER:unwatch(Ref)
        end
    after
        gen_server:stop(Sup)
    end.
