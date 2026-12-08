-module(workerd_rpc_tail).
-behaviour(gen_server).

-export([
    start_link/0,
    publish/3,
    history/2,
    subscribe/1,
    subscribe/2,
    unsubscribe/1,
    unsubscribe/2,
    subscriber_count/0,
    subscriber_count/1
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-define(PG_SCOPE, workerd_rpc_pg).
-define(CLUSTER_TAIL_GROUP, {cluster, tail}).
-define(TAIL_TAB, workerd_rpc_tail_events).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

publish(Worker, Namespace, Events) when is_list(Events) ->
    W = workerd_rpc_config:to_binary(Worker),
    Ns = case Namespace of
        undefined -> <<"default">>;
        <<>> -> <<"default">>;
        _ -> workerd_rpc_config:to_binary(Namespace)
    end,
    gen_server:call(?MODULE, {publish, W, Ns, Events}).

history(Worker, Limit) ->
    W = workerd_rpc_config:to_binary(Worker),
    Lim = max(1, workerd_rpc_config:to_integer(Limit, 50)),
    Items = ets:match_object(?TAIL_TAB, {{W, '_'}, '_'}),
    Sorted = lists:sort(fun({{_, S1}, _}, {{_, S2}, _}) -> S1 =< S2 end, Items),
    Events = [E || {_, E} <- Sorted],
    Len = length(Events),
    case Len > Lim of
        true -> lists:nthtail(Len - Lim, Events);
        false -> Events
    end.

subscribe(Worker) ->
    subscribe(Worker, self()).

subscribe(Worker, Pid) when is_pid(Pid) ->
    W = workerd_rpc_config:to_binary(Worker),
    pg:join(?PG_SCOPE, {tail, W}, Pid).

unsubscribe(Worker) ->
    unsubscribe(Worker, self()).

unsubscribe(Worker, Pid) when is_pid(Pid) ->
    W = workerd_rpc_config:to_binary(Worker),
    pg:leave(?PG_SCOPE, {tail, W}, Pid).

subscriber_count() ->
    try pg:which_groups(?PG_SCOPE) of
        Groups ->
            lists:foldl(
                fun
                    ({tail, _} = G, Acc) ->
                        Acc + length(pg:get_members(?PG_SCOPE, G));
                    (_, Acc) ->
                        Acc
                end,
                0,
                Groups
            )
    catch
        _:_ -> 0
    end.

subscriber_count(Worker) ->
    W = workerd_rpc_config:to_binary(Worker),
    try
        length(pg:get_members(?PG_SCOPE, {tail, W}))
    catch
        _:_ -> 0
    end.

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init([]) ->
    ets:new(?TAIL_TAB, [named_table, ordered_set, protected, {read_concurrency, true}]),
    ok = pg:join(?PG_SCOPE, ?CLUSTER_TAIL_GROUP, self()),
    {ok, #{}}.

handle_call({publish, Worker, Namespace, Events}, _From, State) ->
    Now = erlang:system_time(millisecond),
    Normalized = [normalize_event(Worker, Namespace, Now, E) || E <- Events],
    RingSize = workerd_rpc_config:tail_ring_size(),
    lists:foreach(
        fun(Ev) ->
            Seq = erlang:unique_integer([monotonic, positive]),
            ets:insert(?TAIL_TAB, {{Worker, Seq}, Ev})
        end,
        Normalized
    ),
    trim_ring(Worker, RingSize),

    %% Replicate ring-buffer history to peer tail servers
    lists:foreach(
        fun(PeerPid) ->
            gen_server:cast(PeerPid, {replicate_events, Worker, Normalized})
        end,
        remote_tail_pids()
    ),

    %% Fan out via distributed pg to all local & remote subscribers
    SubsWorker = get_pg_members({tail, Worker}),
    SubsAll = get_pg_members({tail, <<"*">>}),
    Targets = lists:usort(SubsWorker ++ SubsAll),
    lists:foreach(
        fun(Ev) ->
            lists:foreach(fun(Pid) -> Pid ! {tail_event, Worker, Ev} end, Targets)
        end,
        Normalized
    ),
    {reply, {ok, length(Normalized), length(Targets)}, State};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast({replicate_events, Worker, Events}, State) ->
    RingSize = workerd_rpc_config:tail_ring_size(),
    lists:foreach(
        fun(Ev) ->
            Seq = erlang:unique_integer([monotonic, positive]),
            ets:insert(?TAIL_TAB, {{Worker, Seq}, Ev})
        end,
        Events
    ),
    trim_ring(Worker, RingSize),
    {noreply, State};
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    try pg:leave(?PG_SCOPE, ?CLUSTER_TAIL_GROUP, self()) catch _:_ -> ok end,
    ok.

%%%===================================================================
%%% Internal Helpers
%%%===================================================================

normalize_event(Worker, Namespace, Now, Ev) when is_map(Ev) ->
    Ev1 = case maps:is_key(<<"scriptName">>, Ev) of
        true -> Ev;
        false -> Ev#{<<"scriptName">> => Worker}
    end,
    Ev2 = case maps:is_key(<<"eventTimestamp">>, Ev1) of
        true -> Ev1;
        false -> Ev1#{<<"eventTimestamp">> => Now}
    end,
    Ev3 = case maps:is_key(<<"namespace">>, Ev2) of
        true -> Ev2;
        false -> Ev2#{<<"namespace">> => Namespace}
    end,
    Ev3;
normalize_event(Worker, Namespace, Now, Raw) ->
    #{
        <<"scriptName">> => Worker,
        <<"namespace">> => Namespace,
        <<"eventTimestamp">> => Now,
        <<"outcome">> => <<"ok">>,
        <<"logs">> => [#{<<"timestamp">> => Now, <<"level">> => <<"log">>, <<"message">> => [Raw]}],
        <<"exceptions">> => []
    }.

trim_ring(Worker, MaxSize) ->
    Items = ets:match_object(?TAIL_TAB, {{Worker, '_'}, '_'}),
    Len = length(Items),
    case Len > MaxSize of
        true ->
            Sorted = lists:sort(fun({{_, S1}, _}, {{_, S2}, _}) -> S1 =< S2 end, Items),
            ToDrop = lists:sublist(Sorted, Len - MaxSize),
            lists:foreach(fun({K, _}) -> ets:delete(?TAIL_TAB, K) end, ToDrop);
        false ->
            ok
    end.

get_pg_members(Group) ->
    try pg:get_members(?PG_SCOPE, Group)
    catch _:_ -> []
    end.

remote_tail_pids() ->
    [Pid || Pid <- get_pg_members(?CLUSTER_TAIL_GROUP), Pid =/= self()].
