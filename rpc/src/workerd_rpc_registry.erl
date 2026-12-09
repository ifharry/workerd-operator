-module(workerd_rpc_registry).
-behaviour(gen_server).

-export([
    start_link/0,
    %% Routes
    route_upsert/1,
    route_delete/2,
    route_resolve/1,
    route_resolve/2,
    route_list/0,
    route_list/1,
    route_count/0,
    %% Custom Bindings
    binding_register/1,
    binding_unregister/2,
    binding_resolve/2,
    binding_list/0,
    binding_list/1,
    binding_count/0,
    %% KV (HLC + LWW CRDT + Tombstones)
    kv_get/2,
    kv_put/3,
    kv_put/4,
    kv_delete/2,
    kv_incr/3,
    kv_list/2,
    kv_merge_crdt/1,
    kv_digest/0,
    kv_export_entries/0,
    kv_entries_for_digest/1,
    kv_stats/0,
    %% Assets (ETS static asset store)
    asset_put/4,
    asset_get/2,
    asset_list/1,
    %% Queue
    queue_enqueue/2,
    queue_enqueue_batch/2,
    queue_list/2,
    %% PubSub
    pubsub_publish/3,
    pubsub_history/2,
    pubsub_topics/0,
    %% Cluster
    cluster_nodes/0,
    sync_peers/0,
    export_snapshot/0
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-define(PG_SCOPE, workerd_rpc_pg).
-define(CLUSTER_GROUP, {cluster, registry}).

-define(ROUTES_TAB, workerd_rpc_routes).
-define(BINDINGS_TAB, workerd_rpc_bindings).
-define(KV_TAB, workerd_rpc_kv).
-define(QUEUE_TAB, workerd_rpc_queues).
-define(PUBSUB_TAB, workerd_rpc_pubsub).
-define(PUBSUB_SEQ_TAB, workerd_rpc_pubsub_seq).
-define(ASSETS_TAB, workerd_rpc_assets).

-define(MAX_QUEUE_HISTORY, 1000).
-define(MAX_PUBSUB_HISTORY, 200).
-define(KV_SWEEP_INTERVAL_MS, 30000).
-define(TOMBSTONE_TTL_MS, 86400000). %% 24 hours per docs/PROTOCOL.md §10.4

-record(state, {
    discovery_ref :: reference() | undefined,
    discovery_pid :: pid() | undefined,
    discovery_mon :: reference() | undefined,
    sweep_ref :: reference() | undefined,
    hlc :: map()
}).

%%%===================================================================
%%% Public API
%%%===================================================================

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% --- Routes ---

route_upsert(Params) when is_map(Params) ->
    gen_server:call(?MODULE, {route_upsert, Params}).

route_delete(Namespace, Worker) ->
    gen_server:call(?MODULE, {route_delete, norm_ns(Namespace), workerd_rpc_config:to_binary(Worker)}).

route_resolve(Worker) ->
    route_resolve(undefined, Worker).

route_resolve(Namespace, Worker) ->
    W = workerd_rpc_config:to_binary(Worker),
    case Namespace of
        undefined ->
            case ets:lookup(?ROUTES_TAB, {<<"default">>, W}) of
                [{_, Route}] -> {ok, Route};
                [] -> find_route_any_ns(W)
            end;
        <<>> ->
            route_resolve(undefined, W);
        Ns ->
            NsBin = workerd_rpc_config:to_binary(Ns),
            case ets:lookup(?ROUTES_TAB, {NsBin, W}) of
                [{_, Route}] -> {ok, Route};
                [] -> {error, not_found}
            end
    end.

route_list() ->
    route_list(<<>>).

route_list(NsFilter) ->
    Filter = norm_filter(NsFilter),
    All = [Route || {_Key, Route} <- ets:tab2list(?ROUTES_TAB)],
    Filtered = case Filter of
        <<>> -> All;
        Ns -> [R || R <- All, maps:get(<<"namespace">>, R, <<"default">>) =:= Ns]
    end,
    lists:sort(
        fun(A, B) ->
            {maps:get(<<"namespace">>, A, <<>>), maps:get(<<"worker">>, A, <<>>)} =<
                {maps:get(<<"namespace">>, B, <<>>), maps:get(<<"worker">>, B, <<>>)}
        end,
        Filtered
    ).

route_count() ->
    ets:info(?ROUTES_TAB, size).

%% --- Bindings ---

binding_register(Params) when is_map(Params) ->
    gen_server:call(?MODULE, {binding_register, Params}).

binding_unregister(Namespace, BindingType) ->
    gen_server:call(?MODULE, {binding_unregister, norm_ns(Namespace), workerd_rpc_config:to_binary(BindingType)}).

binding_resolve(Namespace, BindingType) ->
    Ns = norm_ns(Namespace),
    Type = workerd_rpc_config:to_binary(BindingType),
    Candidates = [
        {Ns, Type},
        {<<"workerd-system">>, Type},
        {<<"default">>, Type},
        {<<"*">>, Type}
    ],
    case lookup_first(?BINDINGS_TAB, Candidates) of
        {ok, Spec} ->
            {ok, Spec};
        not_found ->
            find_binding_any_ns(Type)
    end.

binding_list() ->
    binding_list(<<>>).

binding_list(NsFilter) ->
    Filter = norm_filter(NsFilter),
    All = [Spec || {_Key, Spec} <- ets:tab2list(?BINDINGS_TAB)],
    Filtered = case Filter of
        <<>> ->
            All;
        Ns ->
            [S || S <- All,
                  maps:get(<<"namespace">>, S, <<>>) =:= Ns orelse
                  maps:get(<<"namespace">>, S, <<>>) =:= <<"workerd-system">> orelse
                  maps:get(<<"builtin">>, S, false) =:= true]
    end,
    lists:sort(
        fun(A, B) ->
            {maps:get(<<"builtin">>, A, false), maps:get(<<"binding_type">>, A, <<>>), maps:get(<<"namespace">>, A, <<>>)} =<
                {maps:get(<<"builtin">>, B, false), maps:get(<<"binding_type">>, B, <<>>), maps:get(<<"namespace">>, B, <<>>)}
        end,
        [format_binding_summary(S) || S <- Filtered]
    ).

binding_count() ->
    ets:info(?BINDINGS_TAB, size).

%% --- KV (HLC + LWW CRDT + Tombstones) ---

kv_get(Namespace, Key) ->
    Ns = norm_ns(Namespace),
    K = workerd_rpc_config:to_binary(Key),
    case ets:lookup(?KV_TAB, {Ns, K}) of
        [{_, _Val, _ExpiresAt, _Hlc, true}] ->
            {error, not_found};
        [{_, Val, ExpiresAt, _Hlc, false}] ->
            case is_expired(ExpiresAt) of
                true ->
                    _ = kv_delete(Ns, K),
                    {error, not_found};
                false ->
                    {ok, Val}
            end;
        [] ->
            maybe_load_kv_from_redis(Ns, K)
    end.

kv_put(Namespace, Key, Value) ->
    kv_put(Namespace, Key, Value, #{}).

kv_put(Namespace, Key, Value, Opts) when is_map(Opts) ->
    gen_server:call(?MODULE, {kv_put, norm_ns(Namespace), workerd_rpc_config:to_binary(Key), Value, Opts}).

kv_delete(Namespace, Key) ->
    gen_server:call(?MODULE, {kv_delete, norm_ns(Namespace), workerd_rpc_config:to_binary(Key)}).

kv_incr(Namespace, Key, Delta) when is_integer(Delta) ->
    gen_server:call(?MODULE, {kv_incr, norm_ns(Namespace), workerd_rpc_config:to_binary(Key), Delta}).

kv_list(Namespace, Opts) when is_map(Opts) ->
    Ns = norm_ns(Namespace),
    Prefix = workerd_rpc_config:to_binary(maps:get(<<"prefix">>, Opts, maps:get(prefix, Opts, <<>>))),
    Limit = max(1, workerd_rpc_config:to_integer(maps:get(<<"limit">>, Opts, maps:get(limit, Opts, 1000)), 1000)),
    Cursor = workerd_rpc_config:to_binary(maps:get(<<"cursor">>, Opts, maps:get(cursor, Opts, <<>>))),
    Now = erlang:system_time(millisecond),
    PrefixLen = byte_size(Prefix),
    Keys0 = ets:foldl(
        fun
            ({{_EntryNs, _EntryKey}, _Val, _Exp, _Hlc, true}, Acc) ->
                Acc;
            ({{EntryNs, EntryKey}, _Val, Exp, _Hlc, false}, Acc) ->
                case EntryNs =:= Ns andalso (Exp =:= infinity orelse Exp > Now) of
                    true ->
                        case PrefixLen =:= 0 orelse binary:part(EntryKey, 0, min(PrefixLen, byte_size(EntryKey))) =:= Prefix of
                            true when Cursor =:= <<>> orelse EntryKey > Cursor ->
                                [EntryKey | Acc];
                            _ ->
                                Acc
                        end;
                    false ->
                        Acc
                end
        end,
        [],
        ?KV_TAB
    ),
    Sorted = lists:sort(Keys0),
    case length(Sorted) > Limit of
        true ->
            Page = lists:sublist(Sorted, Limit),
            NextCursor = lists:last(Page),
            #{keys => Page, list_complete => false, cursor => NextCursor};
        false ->
            #{keys => Sorted, list_complete => true, cursor => undefined}
    end.

kv_merge_crdt(Entries) when is_list(Entries) ->
    gen_server:call(?MODULE, {kv_merge_crdt, Entries}).

kv_digest() ->
    Now = erlang:system_time(millisecond),
    ets:foldl(
        fun({{Ns, Key}, _Val, Exp, Hlc, Deleted}, Acc) ->
            case (Deleted =:= true andalso (Exp =:= infinity orelse Exp > Now)) orelse
                 (Deleted =:= false andalso (Exp =:= infinity orelse Exp > Now)) of
                true ->
                    DigestKey = <<Ns/binary, "\0", Key/binary>>,
                    Acc#{DigestKey => Hlc};
                false ->
                    Acc
            end
        end,
        #{},
        ?KV_TAB
    ).

kv_export_entries() ->
    Now = erlang:system_time(millisecond),
    ets:foldl(
        fun(Entry = {{_Ns, _Key}, _Val, Exp, _Hlc, _Deleted}, Acc) ->
            case Exp =:= infinity orelse Exp > Now of
                true -> [encode_kv_wire_entry(Entry) | Acc];
                false -> Acc
            end
        end,
        [],
        ?KV_TAB
    ).

kv_entries_for_digest(RemoteDigest) when is_map(RemoteDigest) ->
    Now = erlang:system_time(millisecond),
    ets:foldl(
        fun(Entry = {{Ns, Key}, _Val, Exp, LocalHlc, _Deleted}, Acc) ->
            case Exp =:= infinity orelse Exp > Now of
                true ->
                    DigestKey = <<Ns/binary, "\0", Key/binary>>,
                    case maps:get(DigestKey, RemoteDigest, undefined) of
                        undefined ->
                            [encode_kv_wire_entry(Entry) | Acc];
                        RemoteHlc ->
                            case workerd_rpc_hlc:compare(LocalHlc, RemoteHlc) of
                                gt -> [encode_kv_wire_entry(Entry) | Acc];
                                _ -> Acc
                            end
                    end;
                false ->
                    Acc
            end
        end,
        [],
        ?KV_TAB
    );
kv_entries_for_digest(_) ->
    kv_export_entries().

kv_stats() ->
    Now = erlang:system_time(millisecond),
    {Live, Tombs} = ets:foldl(
        fun({{_Ns, _Key}, _Val, Exp, _Hlc, Deleted}, {L, T}) ->
            case Exp =:= infinity orelse Exp > Now of
                false -> {L, T};
                true when Deleted =:= true -> {L, T + 1};
                true -> {L + 1, T}
            end
        end,
        {0, 0},
        ?KV_TAB
    ),
    #{<<"entries">> => Live, <<"tombstones">> => Tombs}.

%% --- Static Assets ---

asset_put(Worker, Path, Body, ContentType) ->
    W = workerd_rpc_config:to_binary(Worker),
    P = norm_asset_path(Path),
    CT = workerd_rpc_config:to_binary(ContentType),
    gen_server:call(?MODULE, {asset_put, W, P, Body, CT}).

asset_get(Worker, Path) ->
    W = workerd_rpc_config:to_binary(Worker),
    P = norm_asset_path(Path),
    case ets:lookup(?ASSETS_TAB, {W, P}) of
        [{_, Body, CT}] -> {ok, Body, CT};
        [] -> {error, not_found}
    end.

asset_list(Worker) ->
    W = workerd_rpc_config:to_binary(Worker),
    Paths = [P || {{_, P}, _B, _CT} <- ets:match_object(?ASSETS_TAB, {{W, '_'}, '_', '_'})],
    lists:sort(Paths).

%% --- Queue ---

queue_enqueue(QueueName, Message) ->
    gen_server:call(?MODULE, {queue_enqueue, workerd_rpc_config:to_binary(QueueName), [Message]}).

queue_enqueue_batch(QueueName, Messages) when is_list(Messages) ->
    gen_server:call(?MODULE, {queue_enqueue, workerd_rpc_config:to_binary(QueueName), Messages}).

queue_list(QueueName, Limit) ->
    Q = workerd_rpc_config:to_binary(QueueName),
    Lim = max(1, workerd_rpc_config:to_integer(Limit, 100)),
    Items = ets:match_object(?QUEUE_TAB, {{Q, '_'}, '_'}),
    Sorted = lists:sort(fun({{_, S1}, _}, {{_, S2}, _}) -> S1 =< S2 end, Items),
    Msgs = [M || {_, M} <- Sorted],
    Len = length(Msgs),
    case Len > Lim of
        true -> lists:nthtail(Len - Lim, Msgs);
        false -> Msgs
    end.

%% --- PubSub ---

pubsub_publish(Topic, Worker, Payload) ->
    gen_server:call(?MODULE, {pubsub_publish, workerd_rpc_config:to_binary(Topic), workerd_rpc_config:to_binary(Worker), Payload}).

pubsub_history(Topic, Limit) ->
    T = workerd_rpc_config:to_binary(Topic),
    Lim = max(1, workerd_rpc_config:to_integer(Limit, 50)),
    Items = ets:match_object(?PUBSUB_TAB, {{T, '_'}, '_'}),
    Sorted = lists:sort(fun({{_, S1}, _}, {{_, S2}, _}) -> S1 =< S2 end, Items),
    Events = [E || {_, E} <- Sorted],
    Len = length(Events),
    case Len > Lim of
        true -> lists:nthtail(Len - Lim, Events);
        false -> Events
    end.

pubsub_topics() ->
    Topics = [T || {T, _Seq} <- ets:tab2list(?PUBSUB_SEQ_TAB)],
    lists:sort(Topics).

%% --- Cluster ---

cluster_nodes() ->
    [node() | lists:sort(nodes())].

sync_peers() ->
    gen_server:call(?MODULE, sync_peers).

export_snapshot() ->
    #{
        routes => ets:tab2list(?ROUTES_TAB),
        bindings => [B || B = {_K, Spec} <- ets:tab2list(?BINDINGS_TAB), maps:get(<<"builtin">>, Spec, false) =/= true],
        kv => ets:tab2list(?KV_TAB)
    }.

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init([]) ->
    ets:new(?ROUTES_TAB, [named_table, set, protected, {read_concurrency, true}]),
    ets:new(?BINDINGS_TAB, [named_table, set, protected, {read_concurrency, true}]),
    ets:new(?KV_TAB, [named_table, set, protected, {read_concurrency, true}]),
    ets:new(?QUEUE_TAB, [named_table, ordered_set, protected, {read_concurrency, true}]),
    ets:new(?PUBSUB_TAB, [named_table, ordered_set, protected, {read_concurrency, true}]),
    ets:new(?PUBSUB_SEQ_TAB, [named_table, set, protected, {read_concurrency, true}]),
    ets:new(?ASSETS_TAB, [named_table, set, protected, {read_concurrency, true}]),

    seed_builtin_bindings(),

    ok = pg:join(?PG_SCOPE, ?CLUSTER_GROUP, self()),
    ok = net_kernel:monitor_nodes(true),

    case node() of
        nonode@nohost ->
            ok;
        _ ->
            self() ! discover_peers
    end,
    SweepRef = erlang:send_after(?KV_SWEEP_INTERVAL_MS, self(), sweep_kv),
    InitHlc = workerd_rpc_hlc:zero(workerd_rpc_config:pop_id()),
    {ok, #state{discovery_ref = undefined, discovery_pid = undefined, discovery_mon = undefined, sweep_ref = SweepRef, hlc = InitHlc}}.

handle_call({route_upsert, Params}, _From, State) ->
    Route = normalize_route(Params),
    Key = {maps:get(<<"namespace">>, Route), maps:get(<<"worker">>, Route)},
    ets:insert(?ROUTES_TAB, {Key, Route}),
    broadcast_sync({route_upsert, Key, Route}),
    {reply, {ok, Route}, State};

handle_call({route_delete, Ns, Worker}, _From, State) ->
    Key = {Ns, Worker},
    ets:delete(?ROUTES_TAB, Key),
    broadcast_sync({route_delete, Key}),
    {reply, ok, State};

handle_call({binding_register, Params}, _From, State) ->
    Spec = normalize_binding(Params),
    Key = {maps:get(<<"namespace">>, Spec), maps:get(<<"binding_type">>, Spec)},
    ets:insert(?BINDINGS_TAB, {Key, Spec}),
    broadcast_sync({binding_register, Key, Spec}),
    {reply, {ok, Spec}, State};

handle_call({binding_unregister, Ns, BindingType}, _From, State) ->
    Key = {Ns, BindingType},
    case ets:lookup(?BINDINGS_TAB, Key) of
        [{_, #{<<"builtin">> := true}}] ->
            %% Never delete built-in fallback entries
            {reply, ok, State};
        _ ->
            ets:delete(?BINDINGS_TAB, Key),
            broadcast_sync({binding_unregister, Key}),
            {reply, ok, State}
    end;

handle_call({kv_put, Ns, Key, Value, Opts}, _From, #state{hlc = PrevHlc} = State) ->
    Now = erlang:system_time(millisecond),
    PopId = workerd_rpc_config:pop_id(),
    Hlc = workerd_rpc_hlc:tick(PrevHlc, PopId),
    ExpiresAt = compute_expiry(Opts, Now),
    Entry = {{Ns, Key}, Value, ExpiresAt, Hlc, false},
    ets:insert(?KV_TAB, Entry),
    maybe_persist_kv_to_redis(Entry),
    broadcast_sync({kv_crdt, Entry}),
    notify_federation_kv(Entry),
    {reply, ok, State#state{hlc = Hlc}};

handle_call({kv_delete, Ns, Key}, _From, #state{hlc = PrevHlc} = State) ->
    Now = erlang:system_time(millisecond),
    PopId = workerd_rpc_config:pop_id(),
    Hlc = workerd_rpc_hlc:tick(PrevHlc, PopId),
    Entry = {{Ns, Key}, tombstone, Now + ?TOMBSTONE_TTL_MS, Hlc, true},
    ets:insert(?KV_TAB, Entry),
    maybe_persist_kv_to_redis(Entry),
    broadcast_sync({kv_crdt, Entry}),
    notify_federation_kv(Entry),
    {reply, ok, State#state{hlc = Hlc}};

handle_call({kv_incr, Ns, Key, Delta}, _From, #state{hlc = PrevHlc} = State) ->
    PopId = workerd_rpc_config:pop_id(),
    Hlc = workerd_rpc_hlc:tick(PrevHlc, PopId),
    {Current, ExpiresAt} = case ets:lookup(?KV_TAB, {Ns, Key}) of
        [{_, _Val, _Exp, _H, true}] ->
            {0, infinity};
        [{_, Val, Exp, _H, false}] ->
            case is_expired(Exp) of
                true -> {0, infinity};
                false -> {workerd_rpc_config:to_integer(Val, 0), Exp}
            end;
        [] ->
            {0, infinity}
    end,
    NewVal = Current + Delta,
    Entry = {{Ns, Key}, NewVal, ExpiresAt, Hlc, false},
    ets:insert(?KV_TAB, Entry),
    maybe_persist_kv_to_redis(Entry),
    broadcast_sync({kv_crdt, Entry}),
    notify_federation_kv(Entry),
    {reply, {ok, NewVal}, State#state{hlc = Hlc}};

handle_call({kv_merge_crdt, WireEntries}, _From, #state{hlc = PrevHlc} = State) ->
    PopId = workerd_rpc_config:pop_id(),
    {Applied, Skipped, NewHlc} = lists:foldl(
        fun(Wire, {AppAcc, SkipAcc, HlcAcc}) ->
            case decode_kv_wire_entry(Wire) of
                {ok, Entry = {_Key, _Val, _Exp, RemoteHlc, _Del}} ->
                    Hlc1 = workerd_rpc_hlc:receive_hlc(HlcAcc, RemoteHlc, PopId),
                    case merge_kv_crdt(Entry) of
                        applied ->
                            maybe_persist_kv_to_redis(Entry),
                            broadcast_sync({kv_crdt, Entry}),
                            {AppAcc + 1, SkipAcc, Hlc1};
                        skipped ->
                            {AppAcc, SkipAcc + 1, Hlc1}
                    end;
                error ->
                    {AppAcc, SkipAcc + 1, HlcAcc}
            end
        end,
        {0, 0, PrevHlc},
        WireEntries
    ),
    {reply, #{<<"applied">> => Applied, <<"skipped">> => Skipped}, State#state{hlc = NewHlc}};

handle_call({asset_put, Worker, Path, Body, CT}, _From, State) ->
    ets:insert(?ASSETS_TAB, {{Worker, Path}, Body, CT}),
    {reply, ok, State};

handle_call({queue_enqueue, QueueName, Messages}, _From, State) ->
    Now = erlang:system_time(millisecond),
    Enqueued = lists:map(
        fun(Msg) ->
            Seq = erlang:unique_integer([monotonic, positive]),
            Record = #{
                <<"seq">> => Seq,
                <<"queue">> => QueueName,
                <<"timestamp_ms">> => Now,
                <<"body">> => Msg
            },
            ets:insert(?QUEUE_TAB, {{QueueName, Seq}, Record}),
            notify_pg({queue, QueueName}, {queue_message, QueueName, Record}),
            Record
        end,
        Messages
    ),
    trim_ordered_prefix(?QUEUE_TAB, QueueName, ?MAX_QUEUE_HISTORY),
    {reply, {ok, length(Enqueued)}, State};

handle_call({pubsub_publish, Topic, Worker, Payload}, _From, State) ->
    Seq = ets:update_counter(?PUBSUB_SEQ_TAB, Topic, {2, 1}, {Topic, 0}),
    Now = erlang:system_time(millisecond),
    Event = #{
        <<"seq">> => Seq,
        <<"topic">> => Topic,
        <<"timestamp_ms">> => Now,
        <<"worker">> => Worker,
        <<"payload">> => Payload
    },
    ets:insert(?PUBSUB_TAB, {{Topic, Seq}, Event}),
    trim_ordered_prefix(?PUBSUB_TAB, Topic, ?MAX_PUBSUB_HISTORY),
    broadcast_sync({pubsub_event, Topic, Seq, Event}),
    notify_pg({pubsub, Topic}, {pubsub_message, Topic, Event}),
    {reply, {ok, #{<<"published">> => true, <<"topic">> => Topic, <<"seq">> => Seq}}, State};

handle_call(sync_peers, _From, State) ->
    Peers = remote_registry_pids(),
    lists:foreach(
        fun(PeerPid) ->
            try pull_snapshot_from(PeerPid) catch _:_ -> ok end
        end,
        Peers
    ),
    {reply, {ok, length(Peers)}, State};

handle_call(get_snapshot, _From, State) ->
    {reply, export_snapshot(), State};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast({sync_op, {route_upsert, Key, Route}}, State) ->
    merge_route(Key, Route),
    {noreply, State};
handle_cast({sync_op, {route_delete, Key}}, State) ->
    ets:delete(?ROUTES_TAB, Key),
    {noreply, State};
handle_cast({sync_op, {binding_register, Key, Spec}}, State) ->
    merge_binding(Key, Spec),
    {noreply, State};
handle_cast({sync_op, {binding_unregister, Key}}, State) ->
    case ets:lookup(?BINDINGS_TAB, Key) of
        [{_, #{<<"builtin">> := true}}] -> ok;
        _ -> ets:delete(?BINDINGS_TAB, Key)
    end,
    {noreply, State};
handle_cast({sync_op, {kv_crdt, Entry}}, #state{hlc = PrevHlc} = State) ->
    {_Key, _Val, _Exp, RemoteHlc, _Del} = Entry,
    NewHlc = workerd_rpc_hlc:receive_hlc(PrevHlc, RemoteHlc, workerd_rpc_config:pop_id()),
    _ = merge_kv_crdt(Entry),
    {noreply, State#state{hlc = NewHlc}};
handle_cast({sync_op, {kv_put, Entry}}, State) ->
    _ = merge_kv(Entry),
    {noreply, State};
handle_cast({sync_op, {kv_delete, Key}}, State) ->
    ets:delete(?KV_TAB, Key),
    {noreply, State};
handle_cast({sync_op, {pubsub_event, Topic, Seq, Event}}, State) ->
    ets:insert(?PUBSUB_TAB, {{Topic, Seq}, Event}),
    _ = ets:update_counter(?PUBSUB_SEQ_TAB, Topic, {2, 0}, {Topic, Seq}),
    trim_ordered_prefix(?PUBSUB_TAB, Topic, ?MAX_PUBSUB_HISTORY),
    {noreply, State};
handle_cast({merge_snapshot, Snapshot}, State) ->
    apply_snapshot(Snapshot),
    {noreply, State};
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(discover_peers, #state{discovery_pid = undefined} = State) ->
    {Pid, MonRef} = spawn_monitor(fun() -> discover_and_connect_peers() end),
    Ref = erlang:send_after(workerd_rpc_config:discovery_interval_ms(), self(), discover_peers),
    {noreply, State#state{discovery_ref = Ref, discovery_pid = Pid, discovery_mon = MonRef}};

handle_info(discover_peers, State) ->
    %% Previous async peer discovery pass still running; skip overlap and reschedule
    Ref = erlang:send_after(workerd_rpc_config:discovery_interval_ms(), self(), discover_peers),
    {noreply, State#state{discovery_ref = Ref}};

handle_info({'DOWN', MonRef, process, Pid, _Reason}, #state{discovery_pid = Pid, discovery_mon = MonRef} = State) ->
    {noreply, State#state{discovery_pid = undefined, discovery_mon = undefined}};

handle_info({nodeup, PeerNode}, State) ->
    %% Async pull + push anti-entropy with newly connected node
    Self = self(),
    spawn(fun() ->
        timer:sleep(100),
        case rpc:call(PeerNode, ?MODULE, export_snapshot, [], 3000) of
            #{routes := _} = Snap ->
                gen_server:cast(Self, {merge_snapshot, Snap});
            _ ->
                ok
        end
    end),
    {noreply, State};

handle_info({nodedown, _PeerNode}, State) ->
    {noreply, State};

handle_info(sweep_kv, State) ->
    Now = erlang:system_time(millisecond),
    Expired = ets:foldl(
        fun
            ({Key, _Val, Exp, _Hlc, _Del}, Acc) ->
                case Exp =/= infinity andalso Exp =< Now of
                    true -> [Key | Acc];
                    false -> Acc
                end;
            (_, Acc) ->
                Acc
        end,
        [],
        ?KV_TAB
    ),
    lists:foreach(fun(K) -> ets:delete(?KV_TAB, K) end, Expired),
    Ref = erlang:send_after(?KV_SWEEP_INTERVAL_MS, self(), sweep_kv),
    {noreply, State#state{sweep_ref = Ref}};

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    try pg:leave(?PG_SCOPE, ?CLUSTER_GROUP, self()) catch _:_ -> ok end,
    ok.

%%%===================================================================
%%% Internal Helpers
%%%===================================================================

seed_builtin_bindings() ->
    Builtins = [
        #{
            <<"binding_type">> => <<"custom_echo">>,
            <<"namespace">> => <<"*">>,
            <<"provider">> => #{
                <<"kind">> => <<"echo">>,
                <<"endpoint">> => <<>>,
                <<"headers">> => #{},
                <<"timeout_ms">> => 5000,
                <<"default_config">> => #{}
            },
            <<"methods">> => [<<"ping">>, <<"echo">>, <<"add">>, <<"info">>],
            <<"description">> => <<"Built-in Erlang/OTP echo & diagnostic custom binding">>,
            <<"builtin">> => true,
            <<"updated_at">> => 0
        },
        #{
            <<"binding_type">> => <<"custom_kv">>,
            <<"namespace">> => <<"*">>,
            <<"provider">> => #{
                <<"kind">> => <<"kv">>,
                <<"endpoint">> => <<>>,
                <<"headers">> => #{},
                <<"timeout_ms">> => 5000,
                <<"default_config">> => #{}
            },
            <<"methods">> => [<<"get">>, <<"put">>, <<"delete">>, <<"incr">>, <<"list">>],
            <<"description">> => <<"Built-in Erlang/OTP ETS-backed key-value custom binding">>,
            <<"builtin">> => true,
            <<"updated_at">> => 0
        },
        #{
            <<"binding_type">> => <<"custom_pubsub">>,
            <<"namespace">> => <<"*">>,
            <<"provider">> => #{
                <<"kind">> => <<"pubsub">>,
                <<"endpoint">> => <<>>,
                <<"headers">> => #{},
                <<"timeout_ms">> => 5000,
                <<"default_config">> => #{}
            },
            <<"methods">> => [<<"publish">>, <<"history">>, <<"topics">>],
            <<"description">> => <<"Built-in Erlang/OTP pg + ETS pub/sub custom binding">>,
            <<"builtin">> => true,
            <<"updated_at">> => 0
        },
        #{
            <<"binding_type">> => <<"custom_redis">>,
            <<"namespace">> => <<"*">>,
            <<"provider">> => #{
                <<"kind">> => <<"redis">>,
                <<"endpoint">> => <<"memory://">>,
                <<"headers">> => #{},
                <<"timeout_ms">> => 5000,
                <<"default_config">> => #{}
            },
            <<"methods">> => [<<"get">>, <<"set">>, <<"del">>, <<"incr">>, <<"expire">>, <<"cmd">>],
            <<"description">> => <<"Built-in Erlang/OTP Redis RESP2 client custom binding">>,
            <<"builtin">> => true,
            <<"updated_at">> => 0
        },
        #{
            <<"binding_type">> => <<"custom_http">>,
            <<"namespace">> => <<"*">>,
            <<"provider">> => #{
                <<"kind">> => <<"http_service">>,
                <<"endpoint">> => <<>>,
                <<"headers">> => #{},
                <<"timeout_ms">> => 5000,
                <<"default_config">> => #{}
            },
            <<"methods">> => [<<"request">>, <<"get">>, <<"post">>, <<"put">>, <<"delete">>],
            <<"description">> => <<"Built-in Erlang/OTP HTTP service/webhook custom binding">>,
            <<"builtin">> => true,
            <<"updated_at">> => 0
        }
    ],
    lists:foreach(
        fun(Spec) ->
            Key = {maps:get(<<"namespace">>, Spec), maps:get(<<"binding_type">>, Spec)},
            ets:insert(?BINDINGS_TAB, {Key, Spec})
        end,
        Builtins
    ).

normalize_route(Params) ->
    Now = erlang:system_time(millisecond),
    Worker = workerd_rpc_config:to_binary(
        maps:get(<<"worker">>, Params, maps:get(<<"name">>, Params, <<>>))
    ),
    Ns = norm_ns(maps:get(<<"namespace">>, Params, <<"default">>)),
    #{
        <<"worker">> => Worker,
        <<"namespace">> => Ns,
        <<"account_id">> => workerd_rpc_config:to_binary(maps:get(<<"account_id">>, Params, <<"default">>)),
        <<"service_url">> => workerd_rpc_config:to_binary(maps:get(<<"service_url">>, Params, <<>>)),
        <<"public_url">> => workerd_rpc_config:to_binary(maps:get(<<"public_url">>, Params, <<>>)),
        <<"version_id">> => workerd_rpc_config:to_binary(maps:get(<<"version_id">>, Params, <<>>)),
        <<"ready">> => maps:get(<<"ready">>, Params, true) =:= true,
        <<"updated_at">> => maps:get(<<"updated_at">>, Params, Now)
    }.

normalize_binding(Params) ->
    Now = erlang:system_time(millisecond),
    BindingType = workerd_rpc_config:to_binary(
        maps:get(<<"binding_type">>, Params, maps:get(<<"name">>, Params, <<>>))
    ),
    Ns = norm_ns(maps:get(<<"namespace">>, Params, <<"default">>)),
    ProviderRaw = workerd_rpc_config:ensure_map(maps:get(<<"provider">>, Params, #{})),
    Kind = workerd_rpc_config:to_binary(
        maps:get(<<"kind">>, ProviderRaw, maps:get(<<"provider_kind">>, Params, <<"echo">>))
    ),
    Endpoint = workerd_rpc_config:to_binary(
        maps:get(<<"endpoint">>, ProviderRaw, maps:get(<<"endpoint">>, Params, <<>>))
    ),
    Headers = workerd_rpc_config:ensure_map(
        maps:get(<<"headers">>, ProviderRaw, maps:get(<<"headers">>, Params, #{}))
    ),
    Secret = workerd_rpc_config:to_binary(
        maps:get(<<"secret">>, ProviderRaw, maps:get(<<"secret">>, Params, <<>>))
    ),
    TimeoutMs = workerd_rpc_config:to_integer(
        maps:get(<<"timeout_ms">>, ProviderRaw, maps:get(<<"timeout_ms">>, Params, 5000)),
        5000
    ),
    DefaultCfg = workerd_rpc_config:ensure_map(
        maps:get(<<"default_config">>, ProviderRaw, maps:get(<<"default_config">>, Params, #{}))
    ),
    Methods = case maps:get(<<"methods">>, Params, []) of
        L when is_list(L) -> [workerd_rpc_config:to_binary(M) || M <- L];
        _ -> []
    end,
    Desc = workerd_rpc_config:to_binary(maps:get(<<"description">>, Params, <<>>)),
    #{
        <<"binding_type">> => BindingType,
        <<"namespace">> => Ns,
        <<"provider">> => #{
            <<"kind">> => Kind,
            <<"endpoint">> => Endpoint,
            <<"headers">> => Headers,
            <<"secret">> => Secret,
            <<"timeout_ms">> => TimeoutMs,
            <<"default_config">> => DefaultCfg
        },
        <<"methods">> => Methods,
        <<"description">> => Desc,
        <<"builtin">> => false,
        <<"updated_at">> => maps:get(<<"updated_at">>, Params, Now)
    }.

format_binding_summary(Spec) ->
    Provider = maps:get(<<"provider">>, Spec, #{}),
    #{
        <<"binding_type">> => maps:get(<<"binding_type">>, Spec, <<>>),
        <<"namespace">> => maps:get(<<"namespace">>, Spec, <<"default">>),
        <<"provider_kind">> => maps:get(<<"kind">>, Provider, <<>>),
        <<"endpoint">> => maps:get(<<"endpoint">>, Provider, <<>>),
        <<"methods">> => maps:get(<<"methods">>, Spec, []),
        <<"description">> => maps:get(<<"description">>, Spec, <<>>),
        <<"builtin">> => maps:get(<<"builtin">>, Spec, false)
    }.

norm_ns(undefined) -> <<"default">>;
norm_ns(null) -> <<"default">>;
norm_ns(<<>>) -> <<"default">>;
norm_ns("") -> <<"default">>;
norm_ns(Ns) -> workerd_rpc_config:to_binary(Ns).

norm_filter(undefined) -> <<>>;
norm_filter(null) -> <<>>;
norm_filter(<<>>) -> <<>>;
norm_filter("") -> <<>>;
norm_filter(Ns) -> workerd_rpc_config:to_binary(Ns).

lookup_first(_Tab, []) ->
    not_found;
lookup_first(Tab, [Key | Rest]) ->
    case ets:lookup(Tab, Key) of
        [{_, Val}] -> {ok, Val};
        [] -> lookup_first(Tab, Rest)
    end.

find_route_any_ns(Worker) ->
    case ets:match_object(?ROUTES_TAB, {{'_', Worker}, '_'}) of
        [{_, Route} | _] -> {ok, Route};
        [] -> {error, not_found}
    end.

find_binding_any_ns(Type) ->
    case ets:match_object(?BINDINGS_TAB, {{'_', Type}, '_'}) of
        [{_, Spec} | _] -> {ok, Spec};
        [] -> {error, not_found}
    end.

compute_expiry(Opts, Now) ->
    case maps:get(<<"ttl">>, Opts, maps:get(ttl, Opts,
         maps:get(<<"expiration_ttl">>, Opts, maps:get(<<"expirationTtl">>, Opts, undefined)))) of
        undefined ->
            case maps:get(<<"expiration">>, Opts, maps:get(expiration, Opts, undefined)) of
                undefined ->
                    infinity;
                EpochSec ->
                    case workerd_rpc_config:to_integer(EpochSec, 0) of
                        S when S > 0 -> S * 1000;
                        _ -> infinity
                    end
            end;
        TtlSec ->
            case workerd_rpc_config:to_integer(TtlSec, 0) of
                S when S > 0 -> Now + (S * 1000);
                _ -> infinity
            end
    end.

is_expired(infinity) ->
    false;
is_expired(ExpiresAt) ->
    erlang:system_time(millisecond) >= ExpiresAt.

trim_ordered_prefix(Tab, Prefix, MaxItems) ->
    Items = ets:match_object(Tab, {{Prefix, '_'}, '_'}),
    Len = length(Items),
    case Len > MaxItems of
        true ->
            Sorted = lists:sort(fun({{_, S1}, _}, {{_, S2}, _}) -> S1 =< S2 end, Items),
            ToDrop = lists:sublist(Sorted, Len - MaxItems),
            lists:foreach(fun({K, _}) -> ets:delete(Tab, K) end, ToDrop);
        false ->
            ok
    end.

remote_registry_pids() ->
    try pg:get_members(?PG_SCOPE, ?CLUSTER_GROUP) of
        Members ->
            [Pid || Pid <- Members, Pid =/= self()]
    catch
        _:_ -> []
    end.

broadcast_sync(Op) ->
    lists:foreach(
        fun(PeerPid) ->
            gen_server:cast(PeerPid, {sync_op, Op})
        end,
        remote_registry_pids()
    ).

notify_pg(Group, Message) ->
    try pg:get_members(?PG_SCOPE, Group) of
        Members ->
            lists:foreach(fun(Pid) -> Pid ! Message end, Members)
    catch
        _:_ -> ok
    end.

pull_snapshot_from(PeerPid) ->
    case gen_server:call(PeerPid, get_snapshot, 3000) of
        #{routes := _} = Snap ->
            apply_snapshot(Snap);
        _ ->
            ok
    end.

apply_snapshot(#{routes := Routes, bindings := Bindings, kv := KvEntries}) ->
    lists:foreach(fun({K, R}) -> merge_route(K, R) end, Routes),
    lists:foreach(fun({K, B}) -> merge_binding(K, B) end, Bindings),
    lists:foreach(fun(E) -> merge_kv(E) end, KvEntries),
    ok.

merge_route(Key, Route) ->
    RemoteTs = maps:get(<<"updated_at">>, Route, 0),
    case ets:lookup(?ROUTES_TAB, Key) of
        [{_, Local}] ->
            case RemoteTs >= maps:get(<<"updated_at">>, Local, 0) of
                true -> ets:insert(?ROUTES_TAB, {Key, Route});
                false -> ok
            end;
        [] ->
            ets:insert(?ROUTES_TAB, {Key, Route})
    end.

merge_binding(Key, Spec) ->
    RemoteTs = maps:get(<<"updated_at">>, Spec, 0),
    case ets:lookup(?BINDINGS_TAB, Key) of
        [{_, #{<<"builtin">> := true}}] ->
            ok;
        [{_, Local}] ->
            case RemoteTs >= maps:get(<<"updated_at">>, Local, 0) of
                true -> ets:insert(?BINDINGS_TAB, {Key, Spec});
                false -> ok
            end;
        [] ->
            ets:insert(?BINDINGS_TAB, {Key, Spec})
    end.

merge_kv(Entry = {_Key, _Val, _Exp, _Hlc, _Del}) ->
    _ = merge_kv_crdt(Entry),
    ok;
merge_kv({Key, Val, Exp, RemoteTs}) ->
    Hlc = #{<<"wall_ms">> => RemoteTs, <<"logical">> => 0, <<"pop_id">> => <<"legacy">>},
    _ = merge_kv_crdt({Key, Val, Exp, Hlc, false}),
    ok.

merge_kv_crdt(Entry = {Key, _Val, _Exp, RemoteHlc, _Del}) ->
    case ets:lookup(?KV_TAB, Key) of
        [{_, _LVal, _LExp, LocalHlc, _LDel}] ->
            case workerd_rpc_hlc:compare(RemoteHlc, LocalHlc) of
                gt ->
                    ets:insert(?KV_TAB, Entry),
                    applied;
                _ ->
                    skipped
            end;
        [] ->
            ets:insert(?KV_TAB, Entry),
            applied
    end.

encode_kv_wire_entry({{Ns, Key}, Val, Exp, Hlc, Deleted}) ->
    ExpWire = case Exp of
        infinity -> null;
        Ms -> Ms
    end,
    Base = #{
        <<"namespace">> => Ns,
        <<"key">> => Key,
        <<"hlc">> => Hlc,
        <<"deleted">> => Deleted,
        <<"expires_at_ms">> => ExpWire
    },
    case Deleted of
        true ->
            Base;
        false when is_binary(Val) ->
            Base#{<<"value_b64">> => base64:encode(Val), <<"encoding">> => <<"binary">>};
        false ->
            Base#{<<"value_json">> => Val, <<"encoding">> => <<"json">>}
    end.

decode_kv_wire_entry(Wire) when is_map(Wire) ->
    Ns = norm_ns(maps:get(<<"namespace">>, Wire, <<"default">>)),
    Key = workerd_rpc_config:to_binary(maps:get(<<"key">>, Wire, <<>>)),
    case Key of
        <<>> ->
            error;
        _ ->
            Hlc = workerd_rpc_hlc:normalize(maps:get(<<"hlc">>, Wire, #{}), <<"remote">>),
            Deleted = maps:get(<<"deleted">>, Wire, false) =:= true,
            Exp = case maps:get(<<"expires_at_ms">>, Wire, null) of
                null -> infinity;
                undefined -> infinity;
                Ms -> workerd_rpc_config:to_integer(Ms, infinity)
            end,
            Val = case Deleted of
                true ->
                    tombstone;
                false ->
                    case maps:get(<<"encoding">>, Wire, <<"json">>) of
                        <<"binary">> ->
                            base64:decode(workerd_rpc_config:to_binary(maps:get(<<"value_b64">>, Wire, <<>>)));
                        _ ->
                            case maps:is_key(<<"value_json">>, Wire) of
                                true -> maps:get(<<"value_json">>, Wire);
                                false -> maps:get(<<"value">>, Wire, <<>>)
                            end
                    end
            end,
            {ok, {{Ns, Key}, Val, Exp, Hlc, Deleted}}
    end;
decode_kv_wire_entry(_) ->
    error.

notify_federation_kv(Entry) ->
    case whereis(workerd_rpc_federation) of
        undefined -> ok;
        Pid -> gen_server:cast(Pid, {replicate_kv, [encode_kv_wire_entry(Entry)]})
    end.

maybe_persist_kv_to_redis(Entry = {{Ns, Key}, _Val, Exp, _Hlc, _Del}) ->
    case workerd_rpc_config:kv_backend() of
        <<"redis">> ->
            case workerd_rpc_config:kv_redis_url() of
                <<>> ->
                    ok;
                Url ->
                    RedisKey = <<"workerd:kv:", Ns/binary, ":", Key/binary>>,
                    Payload = workerd_rpc_config:json_encode(encode_kv_wire_entry(Entry)),
                    Cmd = case Exp of
                        infinity ->
                            [<<"SET">>, RedisKey, Payload];
                        ExpMs ->
                            TtlSec = max(1, (ExpMs - erlang:system_time(millisecond)) div 1000),
                            [<<"SET">>, RedisKey, Payload, <<"EX">>, integer_to_binary(TtlSec)]
                    end,
                    _ = workerd_rpc_provider_redis:exec_command(Url, Cmd),
                    ok
            end;
        _ ->
            ok
    end.

maybe_load_kv_from_redis(Ns, Key) ->
    case workerd_rpc_config:kv_backend() of
        <<"redis">> ->
            case workerd_rpc_config:kv_redis_url() of
                <<>> ->
                    {error, not_found};
                Url ->
                    RedisKey = <<"workerd:kv:", Ns/binary, ":", Key/binary>>,
                    case workerd_rpc_provider_redis:exec_command(Url, [<<"GET">>, RedisKey]) of
                        {ok, Bin} when is_binary(Bin) ->
                            case workerd_rpc_config:json_decode(Bin) of
                                {ok, Wire} when is_map(Wire) ->
                                    case decode_kv_wire_entry(Wire) of
                                        {ok, {_K, _V, _Exp, _Hlc, true}} ->
                                            {error, not_found};
                                        {ok, {_K, Val, Exp, _Hlc, false}} ->
                                            case is_expired(Exp) of
                                                true -> {error, not_found};
                                                false ->
                                                    _ = kv_merge_crdt([Wire]),
                                                    {ok, Val}
                                            end;
                                        error ->
                                            {error, not_found}
                                    end;
                                _ ->
                                    {ok, Bin}
                            end;
                        _ ->
                            {error, not_found}
                    end
            end;
        _ ->
            {error, not_found}
    end.

norm_asset_path(Path) ->
    B = workerd_rpc_config:to_binary(Path),
    case B of
        <<"/", _/binary>> -> B;
        _ -> <<"/", B/binary>>
    end.

discover_and_connect_peers() ->
    StaticPeers = workerd_rpc_config:peers(),
    DnsPeers = discover_dns_peers(),
    AllPeers = lists:usort(StaticPeers ++ DnsPeers) -- [node()],
    lists:foreach(
        fun(PeerNode) ->
            case lists:member(PeerNode, nodes()) of
                true -> ok;
                false -> try net_adm:ping(PeerNode) catch _:_ -> pang end
            end
        end,
        AllPeers
    ).

discover_dns_peers() ->
    case workerd_rpc_config:headless_service() of
        undefined ->
            [];
        Service ->
            Prefix = workerd_rpc_config:node_prefix(),
            UseIp = node_uses_ip(),
            try inet_res:lookup(Service, in, a) of
                Addrs when is_list(Addrs) ->
                    [resolve_dns_peer_node(Prefix, IP, UseIp) || IP <- Addrs];
                _ ->
                    []
            catch
                _:_ -> []
            end
    end.

resolve_dns_peer_node(Prefix, IP, true) ->
    list_to_atom(Prefix ++ "@" ++ inet:ntoa(IP));
resolve_dns_peer_node(Prefix, IP, false) ->
    case inet:gethostbyaddr(IP) of
        {ok, {hostent, HostName, _Aliases, _Type, _Len, _Addrs}} when is_list(HostName), HostName =/= "" ->
            CleanHost = string:trim(HostName, trailing, "."),
            list_to_atom(Prefix ++ "@" ++ CleanHost);
        _ ->
            list_to_atom(Prefix ++ "@" ++ inet:ntoa(IP))
    end.

node_uses_ip() ->
    case string:split(atom_to_list(node()), "@") of
        [_Name, Host] ->
            case inet:parse_address(Host) of
                {ok, _} -> true;
                {error, _} -> false
            end;
        _ ->
            false
    end.
