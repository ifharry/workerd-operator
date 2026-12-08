-module(workerd_rpc_do).
-behaviour(gen_server).

-export([
    start_link/0,
    storage_get/3,
    storage_put/3,
    storage_delete/3,
    storage_delete_all/2,
    storage_list/3,
    storage_transaction/3,
    alarm_set/4,
    alarm_get/2,
    alarm_delete/2,
    lock_acquire/4,
    lock_release/3,
    lock_owner/2,
    fetch_proxy/3
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-define(PG_SCOPE, workerd_rpc_pg).
-define(STORAGE_TAB, workerd_rpc_do_storage).
-define(ALARMS_TAB, workerd_rpc_do_alarms).
-define(LOCKS_TAB, workerd_rpc_do_locks).
-define(ALARM_TICK_MS, 250).

-record(state, {
    alarm_ref :: reference() | undefined
}).

%%%===================================================================
%%% Public API
%%%===================================================================

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

storage_get(Ns, ObjId, Key) when is_binary(Key) ->
    N = workerd_rpc_config:to_binary(Ns),
    O = workerd_rpc_config:to_binary(ObjId),
    case ets:lookup(?STORAGE_TAB, {N, O, Key}) of
        [{_, Val}] -> {ok, Val};
        [] -> {error, not_found}
    end;
storage_get(Ns, ObjId, Keys) when is_list(Keys) ->
    N = workerd_rpc_config:to_binary(Ns),
    O = workerd_rpc_config:to_binary(ObjId),
    Map = lists:foldl(
        fun(K, Acc) ->
            KB = workerd_rpc_config:to_binary(K),
            case ets:lookup(?STORAGE_TAB, {N, O, KB}) of
                [{_, Val}] -> Acc#{KB => Val};
                [] -> Acc
            end
        end,
        #{},
        Keys
    ),
    {ok, Map}.

storage_put(Ns, ObjId, Entries) when is_map(Entries) ->
    gen_server:call(?MODULE, {storage_put, workerd_rpc_config:to_binary(Ns), workerd_rpc_config:to_binary(ObjId), Entries}).

storage_delete(Ns, ObjId, Keys) when is_list(Keys) ->
    gen_server:call(?MODULE, {storage_delete, workerd_rpc_config:to_binary(Ns), workerd_rpc_config:to_binary(ObjId), [workerd_rpc_config:to_binary(K) || K <- Keys]});
storage_delete(Ns, ObjId, Key) ->
    storage_delete(Ns, ObjId, [Key]).

storage_delete_all(Ns, ObjId) ->
    gen_server:call(?MODULE, {storage_delete_all, workerd_rpc_config:to_binary(Ns), workerd_rpc_config:to_binary(ObjId)}).

storage_list(Ns, ObjId, Opts) when is_map(Opts) ->
    N = workerd_rpc_config:to_binary(Ns),
    O = workerd_rpc_config:to_binary(ObjId),
    Prefix = workerd_rpc_config:to_binary(maps:get(<<"prefix">>, Opts, <<>>)),
    Start = maps:get(<<"start">>, Opts, undefined),
    End = maps:get(<<"end">>, Opts, undefined),
    Reverse = maps:get(<<"reverse">>, Opts, false) =:= true,
    Limit = maps:get(<<"limit">>, Opts, undefined),
    PrefixLen = byte_size(Prefix),
    Items = ets:match_object(?STORAGE_TAB, {{N, O, '_'}, '_'}),
    Filtered = [
        {K, V} || {{_, _, K}, V} <- Items,
        PrefixLen =:= 0 orelse (byte_size(K) >= PrefixLen andalso binary:part(K, 0, PrefixLen) =:= Prefix),
        Start =:= undefined orelse K >= workerd_rpc_config:to_binary(Start),
        End =:= undefined orelse K < workerd_rpc_config:to_binary(End)
    ],
    Sorted0 = lists:sort(fun({K1, _}, {K2, _}) -> K1 =< K2 end, Filtered),
    Sorted = case Reverse of
        true -> lists:reverse(Sorted0);
        false -> Sorted0
    end,
    Limited = case Limit of
        undefined -> Sorted;
        L -> lists:sublist(Sorted, max(0, workerd_rpc_config:to_integer(L, 1000)))
    end,
    {ok, maps:from_list(Limited)}.

storage_transaction(Ns, ObjId, Ops) when is_list(Ops) ->
    gen_server:call(?MODULE, {storage_transaction, workerd_rpc_config:to_binary(Ns), workerd_rpc_config:to_binary(ObjId), Ops}).

alarm_set(Ns, ObjId, ScheduledMs, TargetUrl) ->
    gen_server:call(?MODULE, {
        alarm_set,
        workerd_rpc_config:to_binary(Ns),
        workerd_rpc_config:to_binary(ObjId),
        workerd_rpc_config:to_integer(ScheduledMs, erlang:system_time(millisecond)),
        workerd_rpc_config:to_binary(TargetUrl)
    }).

alarm_get(Ns, ObjId) ->
    case ets:lookup(?ALARMS_TAB, {workerd_rpc_config:to_binary(Ns), workerd_rpc_config:to_binary(ObjId)}) of
        [{_, #{scheduled_ms := Ms}}] -> {ok, Ms};
        [] -> {ok, null}
    end.

alarm_delete(Ns, ObjId) ->
    gen_server:call(?MODULE, {alarm_delete, workerd_rpc_config:to_binary(Ns), workerd_rpc_config:to_binary(ObjId)}).

lock_acquire(Ns, ObjId, Owner, TtlMs) ->
    gen_server:call(?MODULE, {
        lock_acquire,
        workerd_rpc_config:to_binary(Ns),
        workerd_rpc_config:to_binary(ObjId),
        workerd_rpc_config:to_binary(Owner),
        max(100, workerd_rpc_config:to_integer(TtlMs, 10000))
    }).

lock_release(Ns, ObjId, Token) ->
    gen_server:call(?MODULE, {
        lock_release,
        workerd_rpc_config:to_binary(Ns),
        workerd_rpc_config:to_binary(ObjId),
        workerd_rpc_config:to_binary(Token)
    }).

lock_owner(Ns, ObjId) ->
    Now = erlang:system_time(millisecond),
    case ets:lookup(?LOCKS_TAB, {workerd_rpc_config:to_binary(Ns), workerd_rpc_config:to_binary(ObjId)}) of
        [{_, #{owner := Owner, expires_at_ms := Exp}}] when Exp > Now ->
            {ok, #{<<"owner">> => Owner, <<"expires_at_ms">> => Exp}};
        _ ->
            {error, unlocked}
    end.

fetch_proxy(Ns, ObjId, ReqMap) when is_map(ReqMap) ->
    N = workerd_rpc_config:to_binary(Ns),
    O = workerd_rpc_config:to_binary(ObjId),
    TargetUrl = workerd_rpc_config:to_binary(maps:get(<<"target_url">>, ReqMap, <<>>)),
    case TargetUrl of
        <<>> ->
            OwnerInfo = case lock_owner(N, O) of
                {ok, Info} -> Info;
                {error, unlocked} -> #{<<"owner">> => workerd_rpc_config:node_bin()}
            end,
            {ok, #{
                <<"namespace">> => N,
                <<"object_id">> => O,
                <<"routed_to">> => maps:get(<<"owner">>, OwnerInfo),
                <<"method">> => maps:get(<<"method">>, ReqMap, <<"GET">>),
                <<"path">> => maps:get(<<"path">>, ReqMap, <<"/">>),
                <<"node">> => workerd_rpc_config:node_bin()
            }};
        Url ->
            Payload = workerd_rpc_config:json_encode(ReqMap#{<<"namespace">> => N, <<"object_id">> => O}),
            case httpc:request(post, {binary_to_list(Url), [], "application/json", Payload}, [{timeout, 5000}], [{body_format, binary}]) of
                {ok, {{_, Status, _}, _Hdrs, Body}} ->
                    {ok, #{<<"status">> => Status, <<"body">> => Body}};
                {error, Reason} ->
                    {error, <<"do_fetch_error">>, workerd_rpc_config:to_binary(Reason)}
            end
    end.

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init([]) ->
    ets:new(?STORAGE_TAB, [named_table, ordered_set, protected, {read_concurrency, true}]),
    ets:new(?ALARMS_TAB, [named_table, set, protected, {read_concurrency, true}]),
    ets:new(?LOCKS_TAB, [named_table, set, protected, {read_concurrency, true}]),
    Ref = erlang:send_after(?ALARM_TICK_MS, self(), check_alarms),
    {ok, #state{alarm_ref = Ref}}.

handle_call({storage_put, Ns, ObjId, Entries}, _From, State) ->
    maps:foreach(
        fun(K, V) ->
            ets:insert(?STORAGE_TAB, {{Ns, ObjId, workerd_rpc_config:to_binary(K)}, V})
        end,
        Entries
    ),
    maybe_persist_do_state(Ns, ObjId),
    {reply, ok, State};

handle_call({storage_delete, Ns, ObjId, Keys}, _From, State) ->
    Deleted = lists:foldl(
        fun(K, Acc) ->
            case ets:lookup(?STORAGE_TAB, {Ns, ObjId, K}) of
                [{_, _}] ->
                    ets:delete(?STORAGE_TAB, {Ns, ObjId, K}),
                    Acc + 1;
                [] ->
                    Acc
            end
        end,
        0,
        Keys
    ),
    maybe_persist_do_state(Ns, ObjId),
    {reply, {ok, Deleted}, State};

handle_call({storage_delete_all, Ns, ObjId}, _From, State) ->
    Items = ets:match_object(?STORAGE_TAB, {{Ns, ObjId, '_'}, '_'}),
    lists:foreach(fun({K, _}) -> ets:delete(?STORAGE_TAB, K) end, Items),
    {reply, {ok, length(Items)}, State};

handle_call({storage_transaction, Ns, ObjId, Ops}, _From, State) ->
    %% Execute atomic sequence of put/delete ops inside single gen_server turn
    Results = lists:map(
        fun
            (#{<<"op">> := <<"put">>, <<"entries">> := Entries}) when is_map(Entries) ->
                maps:foreach(
                    fun(K, V) ->
                        ets:insert(?STORAGE_TAB, {{Ns, ObjId, workerd_rpc_config:to_binary(K)}, V})
                    end,
                    Entries
                ),
                #{<<"ok">> => true, <<"op">> => <<"put">>};
            (#{<<"op">> := <<"put">>, <<"key">> := K, <<"value">> := V}) ->
                ets:insert(?STORAGE_TAB, {{Ns, ObjId, workerd_rpc_config:to_binary(K)}, V}),
                #{<<"ok">> => true, <<"op">> => <<"put">>};
            (#{<<"op">> := <<"delete">>, <<"key">> := K}) ->
                ets:delete(?STORAGE_TAB, {Ns, ObjId, workerd_rpc_config:to_binary(K)}),
                #{<<"ok">> => true, <<"op">> => <<"delete">>};
            (#{<<"op">> := <<"delete">>, <<"keys">> := Keys}) when is_list(Keys) ->
                lists:foreach(
                    fun(K) -> ets:delete(?STORAGE_TAB, {Ns, ObjId, workerd_rpc_config:to_binary(K)}) end,
                    Keys
                ),
                #{<<"ok">> => true, <<"op">> => <<"delete">>};
            (_) ->
                #{<<"ok">> => false, <<"error">> => <<"unsupported_op">>}
        end,
        Ops
    ),
    {reply, {ok, Results}, State};

handle_call({alarm_set, Ns, ObjId, ScheduledMs, TargetUrl}, _From, State) ->
    ets:insert(?ALARMS_TAB, {{Ns, ObjId}, #{
        namespace => Ns,
        object_id => ObjId,
        scheduled_ms => ScheduledMs,
        target_url => TargetUrl
    }}),
    {reply, ok, State};

handle_call({alarm_delete, Ns, ObjId}, _From, State) ->
    ets:delete(?ALARMS_TAB, {Ns, ObjId}),
    {reply, ok, State};

handle_call({lock_acquire, Ns, ObjId, Owner, TtlMs}, _From, State) ->
    Now = erlang:system_time(millisecond),
    Key = {Ns, ObjId},
    case ets:lookup(?LOCKS_TAB, Key) of
        [{_, #{owner := CurOwner, expires_at_ms := Exp}}] when Exp > Now, CurOwner =/= Owner ->
            {reply, {error, locked, CurOwner, Exp}, State};
        [{_, #{owner := Owner, token := CurTok, expires_at_ms := Exp}}] when Exp > Now ->
            NewExp = Now + TtlMs,
            ets:insert(?LOCKS_TAB, {Key, #{owner => Owner, token => CurTok, expires_at_ms => NewExp}}),
            {reply, {ok, #{<<"acquired">> => true, <<"owner">> => Owner, <<"token">> => CurTok, <<"expires_at_ms">> => NewExp}}, State};
        _ ->
            Token = base64:encode(crypto:strong_rand_bytes(12)),
            NewExp = Now + TtlMs,
            ets:insert(?LOCKS_TAB, {Key, #{owner => Owner, token => Token, expires_at_ms => NewExp}}),
            {reply, {ok, #{<<"acquired">> => true, <<"owner">> => Owner, <<"token">> => Token, <<"expires_at_ms">> => NewExp}}, State}
    end;

handle_call({lock_release, Ns, ObjId, Token}, _From, State) ->
    Key = {Ns, ObjId},
    case ets:lookup(?LOCKS_TAB, Key) of
        [{_, #{token := Token}}] ->
            ets:delete(?LOCKS_TAB, Key),
            {reply, {ok, true}, State};
        _ ->
            {reply, {ok, false}, State}
    end;

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(check_alarms, State) ->
    Ref = erlang:send_after(?ALARM_TICK_MS, self(), check_alarms),
    case workerd_rpc_leader:is_local_leader() of
        true ->
            Now = erlang:system_time(millisecond),
            Due = ets:foldl(
                fun({Key, #{scheduled_ms := SchedMs} = Alarm}, Acc) ->
                    case SchedMs =< Now of
                        true -> [{Key, Alarm} | Acc];
                        false -> Acc
                    end
                end,
                [],
                ?ALARMS_TAB
            ),
            lists:foreach(
                fun({Key, Alarm}) ->
                    ets:delete(?ALARMS_TAB, Key),
                    spawn(fun() -> dispatch_alarm(Alarm, Now) end)
                end,
                Due
            );
        false ->
            ok
    end,
    {noreply, State#state{alarm_ref = Ref}};

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

%%%===================================================================
%%% Alarm Dispatch
%%%===================================================================

dispatch_alarm(#{namespace := Ns, object_id := ObjId, scheduled_ms := SchedMs, target_url := TargetUrl}, FiredMs) ->
    Event = #{
        <<"namespace">> => Ns,
        <<"object_id">> => ObjId,
        <<"scheduled_ms">> => SchedMs,
        <<"fired_ms">> => FiredMs
    },
    notify_pg({do_alarm, Ns, ObjId}, {do_alarm, Ns, ObjId, Event}),
    case TargetUrl of
        <<>> ->
            ok;
        Url ->
            Payload = workerd_rpc_config:json_encode(Event),
            _ = httpc:request(post, {binary_to_list(Url), [], "application/json", Payload}, [{timeout, 5000}], []),
            ok
    end.

notify_pg(Group, Msg) ->
    try pg:get_members(?PG_SCOPE, Group) of
        Members -> lists:foreach(fun(Pid) -> Pid ! Msg end, Members)
    catch
        _:_ -> ok
    end.

maybe_persist_do_state(Ns, ObjId) ->
    case workerd_rpc_config:do_backend() of
        <<"filesystem">> ->
            Items = ets:match_object(?STORAGE_TAB, {{Ns, ObjId, '_'}, '_'}),
            Map = maps:from_list([{K, V} || {{_, _, K}, V} <- Items]),
            Path = filename:join([binary_to_list(workerd_rpc_config:do_data_dir()), binary_to_list(Ns), binary_to_list(ObjId) ++ ".json"]),
            _ = filelib:ensure_dir(Path),
            _ = file:write_file(Path, workerd_rpc_config:json_encode(Map)),
            ok;
        <<"redis">> ->
            case workerd_rpc_config:kv_redis_url() of
                <<>> -> ok;
                Url ->
                    Items = ets:match_object(?STORAGE_TAB, {{Ns, ObjId, '_'}, '_'}),
                    Map = maps:from_list([{K, V} || {{_, _, K}, V} <- Items]),
                    RKey = <<"workerd:do:", Ns/binary, ":", ObjId/binary>>,
                    _ = workerd_rpc_provider_redis:exec_command(Url, [<<"SET">>, RKey, workerd_rpc_config:json_encode(Map)]),
                    ok
            end;
        _ ->
            ok
    end.
