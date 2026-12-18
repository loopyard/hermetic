%% Both endpoints run in one VM. Use the memory transport for this example.
-module(tether_ping).
-behaviour(supervisor).
-behaviour(tether).
-export([init/1, handle_call/2, run/0]).

init([]) ->
    Common = [{protocol, <<"ping">>}, {versions, [1]},
              {transport, memory}, {address, make_ref()}, {anyone, true}],
    Listener = tether:listener_child_spec([{handler, ?MODULE} | Common]),
    Client = tether:client_child_spec([{name, ping_client} | Common]),
    {ok, {#{strategy => rest_for_one}, [Listener, Client]}}.

handle_call({ping, N}, #{version := 1}) when is_integer(N) ->
    {pong, N}.

run() ->
    {ok, Sup} = supervisor:start_link(?MODULE, []),
    try
        Ref = tether:watch(ping_client),
        try
            receive
                {tether, Ref, up} -> tether:call(ping_client, {ping, 42}, 1000)
            after 5000 ->
                {error, connect_timeout}
            end
        after
            tether:unwatch(Ref)
        end
    after
        gen_server:stop(Sup)
    end.
