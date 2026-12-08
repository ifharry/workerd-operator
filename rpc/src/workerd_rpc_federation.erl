-module(workerd_rpc_federation).
-behaviour(gen_server).

-export([
    start_link/0,
    pop_info/0,
    peers/0,
    status/0,
    configure/1,
    add_peer/1,
    remove_peer/1,
    sync_now/0,
    %% Worker Version Replication
    version_publish/1,
    version_list/0,
    version_get/2,
    version_count/0,
    %% Federation HTTP handlers
    handle_kv_replicate/1,
    handle_kv_sync/1,
    handle_versions_replicate/1,
    handle_versions_sync/1,
    %% Peer HTTP helper
    post_peer/3
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-define(PG_SCOPE, workerd_rpc_pg).
-define(VERSIONS_GROUP, {cluster, versions}).
-define(VERSIONS_TAB, workerd_rpc_versions).
-define(POP_INFO_KEY, {workerd_rpc_federation, pop_info}).
-define(PEERS_TAB, workerd_rpc_fed_peers).

-record(state, {
    sync_ref :: reference() | undefined,
    sync_in_flight :: boolean(),
    sync_count :: non_neg_integer(),
    hlc :: map()
}).

%%%===================================================================
%%% Public API
%%%===================================================================

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

pop_info() ->
    persistent_term:get(?POP_INFO_KEY, default_pop_info()).

peers() ->
    case ets:whereis(?PEERS_TAB) of
        undefined -> [];
        _ ->
            List = [P || {_Id, P} <- ets:tab2list(?PEERS_TAB)],
            lists:sort(fun(A, B) -> maps:get(<<"id">>, A, <<>>) =< maps:get(<<"id">>, B, <<>>) end, List)
    end.

status() ->
    Info = pop_info(),
    LeaderStatus = workerd_rpc_leader:status(),
    GlobalLeaderPop = maps:get(<<"global_leader_pop">>, LeaderStatus, <<>>),
    PeersList = [
        P#{<<"is_global_leader">> => (maps:get(<<"id">>, P, <<>>) =:= GlobalLeaderPop)}
        || P <- peers()
    ],
    KvStats0 = workerd_rpc_registry:kv_stats(),
    SyncCount = gen_server:call(?MODULE, get_sync_count),
    #{
        <<"pop_id">> => maps:get(<<"pop_id">>, Info),
        <<"region">> => maps:get(<<"region">>, Info),
        <<"priority">> => maps:get(<<"priority">>, Info),
        <<"public_url">> => maps:get(<<"public_url">>, Info),
        <<"federation_enabled">> => maps:get(<<"federation_enabled">>, Info, false),
        <<"local_leader">> => maps:get(<<"local_leader">>, LeaderStatus),
        <<"is_local_leader">> => maps:get(<<"is_local_leader">>, LeaderStatus),
        <<"local_term">> => maps:get(<<"local_term">>, LeaderStatus),
        <<"global_leader_pop">> => GlobalLeaderPop,
        <<"is_global_leader">> => maps:get(<<"is_global_leader">>, LeaderStatus),
        <<"global_term">> => maps:get(<<"global_term">>, LeaderStatus),
        <<"lease_expires_at_ms">> => maps:get(<<"lease_expires_at_ms">>, LeaderStatus),
        <<"peers">> => PeersList,
        <<"kv_stats">> => KvStats0#{<<"sync_count">> => SyncCount},
        <<"version_count">> => version_count(),
        <<"storage_backends">> => workerd_rpc_config:storage_backends()
    }.

configure(Params) when is_map(Params) ->
    gen_server:call(?MODULE, {configure, Params}).

add_peer(PeerMap) when is_map(PeerMap) ->
    gen_server:call(?MODULE, {add_peer, PeerMap}).

remove_peer(PeerId) ->
    gen_server:call(?MODULE, {remove_peer, workerd_rpc_config:to_binary(PeerId)}).

sync_now() ->
    gen_server:call(?MODULE, sync_now, 15000).

version_publish(VersionMap) when is_map(VersionMap) ->
    gen_server:call(?MODULE, {version_publish, VersionMap}).

version_list() ->
    case ets:whereis(?VERSIONS_TAB) of
        undefined -> [];
        _ ->
            All = [V || {_K, V} <- ets:tab2list(?VERSIONS_TAB)],
            lists:sort(
                fun(A, B) ->
                    {maps:get(<<"namespace">>, A, <<>>), maps:get(<<"script_name">>, A, <<>>)} =<
                        {maps:get(<<"namespace">>, B, <<>>), maps:get(<<"script_name">>, B, <<>>)}
                end,
                All
            )
    end.

version_get(Namespace, ScriptName) ->
    Ns = norm_ns(Namespace),
    Name = workerd_rpc_config:to_binary(ScriptName),
    case ets:lookup(?VERSIONS_TAB, {Ns, Name}) of
        [{_, Ver}] -> {ok, Ver};
        [] -> {error, not_found}
    end.

version_count() ->
    case ets:whereis(?VERSIONS_TAB) of
        undefined -> 0;
        _ -> ets:info(?VERSIONS_TAB, size)
    end.

handle_kv_replicate(Payload) when is_map(Payload) ->
    Entries = case maps:get(<<"entries">>, Payload, []) of
        L when is_list(L) -> L;
        _ -> []
    end,
    workerd_rpc_registry:kv_merge_crdt(Entries).

handle_kv_sync(Payload) when is_map(Payload) ->
    Incoming = case maps:get(<<"entries">>, Payload, []) of
        L when is_list(L) -> L;
        _ -> []
    end,
    #{<<"applied">> := Applied} = workerd_rpc_registry:kv_merge_crdt(Incoming),
    RemoteDigest = case maps:get(<<"digest">>, Payload, maps:get(<<"since_hlc_map">>, Payload, undefined)) of
        M when is_map(M) -> M;
        _ -> undefined
    end,
    OutEntries = case RemoteDigest of
        undefined -> workerd_rpc_registry:kv_export_entries();
        _ -> workerd_rpc_registry:kv_entries_for_digest(RemoteDigest)
    end,
    #{
        <<"applied">> => Applied,
        <<"entries">> => OutEntries,
        <<"digest">> => workerd_rpc_registry:kv_digest()
    }.

handle_versions_replicate(Payload) when is_map(Payload) ->
    Versions = case maps:get(<<"versions">>, Payload, undefined) of
        L when is_list(L) -> L;
        _ ->
            case maps:get(<<"version">>, Payload, undefined) of
                V when is_map(V) -> [V];
                _ -> []
            end
    end,
    gen_server:call(?MODULE, {merge_versions, Versions}).

handle_versions_sync(Payload) when is_map(Payload) ->
    IncomingVersions = case maps:get(<<"versions">>, Payload, []) of
        L when is_list(L) -> L;
        _ -> []
    end,
    _ = case IncomingVersions of
        [] -> ok;
        _ -> gen_server:call(?MODULE, {merge_versions, IncomingVersions})
    end,
    RemoteDigests = workerd_rpc_config:ensure_map(maps:get(<<"digests">>, Payload, #{})),
    Missing = lists:filter(
        fun(Ver) ->
            Key = version_digest_key(Ver),
            LocalHlc = maps:get(<<"hlc">>, Ver, #{}),
            case maps:get(Key, RemoteDigests, undefined) of
                undefined ->
                    true;
                RemoteInfo when is_map(RemoteInfo) ->
                    RemoteHlc = maps:get(<<"hlc">>, RemoteInfo, #{}),
                    workerd_rpc_hlc:compare(LocalHlc, RemoteHlc) =:= gt;
                _ ->
                    true
            end
        end,
        version_list()
    ),
    #{
        <<"missing_versions">> => Missing,
        <<"digests">> => build_version_digests()
    }.

post_peer(Peer, Path, BodyMap) ->
    Endpoint = string:trim(workerd_rpc_config:to_binary(maps:get(<<"endpoint">>, Peer, <<>>)), trailing, "/"),
    PeerId = workerd_rpc_config:to_binary(maps:get(<<"id">>, Peer, Endpoint)),
    Url = binary_to_list(<<Endpoint/binary, Path/binary>>),
    Token = maps:get(<<"federation_token">>, pop_info(), workerd_rpc_config:federation_token()),
    BaseHeaders = [{"content-type", "application/json"}],
    Headers = case Token of
        <<>> -> BaseHeaders;
        T -> [{"x-workerd-federation-token", binary_to_list(T)} | BaseHeaders]
    end,
    Payload = workerd_rpc_config:json_encode(BodyMap),
    T0 = erlang:monotonic_time(millisecond),
    HttpOpts = [{timeout, 2500}, {connect_timeout, 1500}],
    Res = httpc:request(post, {Url, Headers, "application/json", Payload}, HttpOpts, [{body_format, binary}]),
    Rtt = max(0, erlang:monotonic_time(millisecond) - T0),
    case Res of
        {ok, {{_Vsn, Status, _Reason}, _RespHdrs, RespBody}} when Status >= 200, Status < 300 ->
            record_peer_health(PeerId, <<"healthy">>, Rtt),
            case workerd_rpc_config:json_decode(RespBody) of
                {ok, Decoded} -> {ok, Decoded};
                _ -> {ok, #{}}
            end;
        {ok, {{_Vsn, Status, _Reason}, _RespHdrs, RespBody}} ->
            record_peer_health(PeerId, <<"degraded">>, Rtt),
            {error, {http_status, Status, RespBody}};
        {error, Reason} ->
            record_peer_health(PeerId, <<"unreachable">>, Rtt),
            {error, Reason}
    end.

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init([]) ->
    ets:new(?VERSIONS_TAB, [named_table, set, public, {read_concurrency, true}]),
    ets:new(?PEERS_TAB, [named_table, set, public, {read_concurrency, true}]),

    Info = default_pop_info(),
    persistent_term:put(?POP_INFO_KEY, Info),
    seed_peers(workerd_rpc_config:federation_peers()),

    ok = pg:join(?PG_SCOPE, ?VERSIONS_GROUP, self()),

    SyncRef = schedule_sync(maps:get(<<"sync_interval_ms">>, Info, 5000)),
    {ok, #state{
        sync_ref = SyncRef,
        sync_in_flight = false,
        sync_count = 0,
        hlc = workerd_rpc_hlc:zero(maps:get(<<"pop_id">>, Info))
    }}.

handle_call(get_sync_count, _From, #state{sync_count = C} = State) ->
    {reply, C, State};

handle_call({configure, Params}, _From, State) ->
    OldInfo = pop_info(),
    NewPopId = workerd_rpc_config:to_binary(maps:get(<<"pop_id">>, Params, maps:get(<<"pop_id">>, OldInfo))),
    NewRegion = workerd_rpc_config:to_binary(maps:get(<<"region">>, Params, maps:get(<<"region">>, OldInfo))),
    NewPrio = workerd_rpc_config:to_integer(maps:get(<<"priority">>, Params, maps:get(<<"priority">>, OldInfo)), 100),
    NewPubUrl = workerd_rpc_config:to_binary(maps:get(<<"public_url">>, Params, maps:get(<<"public_url">>, OldInfo))),
    NewToken = case maps:is_key(<<"federation_token">>, Params) of
        true -> workerd_rpc_config:to_binary(maps:get(<<"federation_token">>, Params));
        false -> maps:get(<<"federation_token">>, OldInfo, <<>>)
    end,
    NewSyncMs = max(200, workerd_rpc_config:to_integer(
        maps:get(<<"sync_interval_ms">>, Params, maps:get(<<"sync_interval_ms">>, OldInfo, 5000)),
        5000
    )),
    NewLeaseMs = max(500, workerd_rpc_config:to_integer(
        maps:get(<<"lease_ttl_ms">>, Params, maps:get(<<"lease_ttl_ms">>, OldInfo, 15000)),
        15000
    )),
    case maps:get(<<"peers">>, Params, undefined) of
        PeersList when is_list(PeersList) ->
            ets:delete_all_objects(?PEERS_TAB),
            seed_peers(PeersList);
        _ ->
            ok
    end,
    FedEnabled = case maps:get(<<"federation_enabled">>, Params, undefined) of
        B when is_boolean(B) -> B;
        _ -> peers() =/= []
    end,
    NewInfo = #{
        <<"pop_id">> => NewPopId,
        <<"region">> => NewRegion,
        <<"priority">> => NewPrio,
        <<"public_url">> => NewPubUrl,
        <<"federation_enabled">> => FedEnabled,
        <<"federation_token">> => NewToken,
        <<"sync_interval_ms">> => NewSyncMs,
        <<"lease_ttl_ms">> => NewLeaseMs
    },
    persistent_term:put(?POP_INFO_KEY, NewInfo),
    workerd_rpc_leader:peers_updated(),
    {reply, #{<<"configured">> => true, <<"pop_id">> => NewPopId, <<"peers">> => length(peers())}, State};

handle_call({add_peer, PeerMap}, _From, State) ->
    Peer = normalize_peer(PeerMap),
    PeerId = maps:get(<<"id">>, Peer),
    ets:insert(?PEERS_TAB, {PeerId, Peer}),
    Info = pop_info(),
    persistent_term:put(?POP_INFO_KEY, Info#{<<"federation_enabled">> => true}),
    workerd_rpc_leader:peers_updated(),
    {reply, #{<<"added">> => true, <<"peer">> => Peer}, State};

handle_call({remove_peer, PeerId}, _From, State) ->
    ets:delete(?PEERS_TAB, PeerId),
    workerd_rpc_leader:peers_updated(),
    {reply, #{<<"removed">> => true, <<"id">> => PeerId}, State};

handle_call({version_publish, VersionMap}, _From, #state{hlc = PrevHlc} = State) ->
    PopId = maps:get(<<"pop_id">>, pop_info()),
    Hlc = case maps:is_key(<<"hlc">>, VersionMap) of
        true ->
            RemoteHlc = workerd_rpc_hlc:normalize(maps:get(<<"hlc">>, VersionMap), PopId),
            workerd_rpc_hlc:receive_hlc(PrevHlc, RemoteHlc, PopId),
            RemoteHlc;
        false ->
            workerd_rpc_hlc:tick(PrevHlc, PopId)
    end,
    Ver = normalize_version(VersionMap, PopId, Hlc),
    _ = merge_version(Ver),
    broadcast_version_intra_pop(Ver),
    push_versions_to_peers_async([Ver]),
    NewHlc = case workerd_rpc_hlc:compare(Hlc, PrevHlc) of
        gt -> Hlc;
        _ -> PrevHlc
    end,
    {reply, {ok, Ver}, State#state{hlc = NewHlc}};

handle_call({merge_versions, Versions}, _From, #state{hlc = PrevHlc} = State) ->
    PopId = maps:get(<<"pop_id">>, pop_info()),
    {Applied, Skipped, NewHlc} = lists:foldl(
        fun(V, {App, Skip, HAcc}) when is_map(V) ->
            VHlc = workerd_rpc_hlc:normalize(maps:get(<<"hlc">>, V, #{}), <<"remote">>),
            H1 = workerd_rpc_hlc:receive_hlc(HAcc, VHlc, PopId),
            Norm = normalize_version(V, maps:get(<<"origin_pop">>, V, <<"remote">>), VHlc),
            case merge_version(Norm) of
                applied ->
                    broadcast_version_intra_pop(Norm),
                    {App + 1, Skip, H1};
                skipped ->
                    {App, Skip + 1, H1}
            end;
           (_, Acc) ->
            Acc
        end,
        {0, 0, PrevHlc},
        Versions
    ),
    {reply, #{<<"applied">> => Applied, <<"skipped">> => Skipped}, State#state{hlc = NewHlc}};

handle_call(sync_now, From, State) ->
    Self = self(),
    spawn(fun() ->
        PeerResults = run_full_sync(),
        gen_server:cast(Self, sync_done),
        gen_server:reply(From, #{<<"synced_peers">> => length(PeerResults), <<"results">> => PeerResults})
    end),
    {noreply, State};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast({replicate_kv, WireEntries}, State) ->
    case peers() of
        [] ->
            ok;
        Peers ->
            Body = #{<<"entries">> => WireEntries, <<"origin_pop">> => maps:get(<<"pop_id">>, pop_info())},
            spawn(fun() ->
                lists:foreach(
                    fun(Peer) ->
                        _ = post_peer(Peer, <<"/rpc/v1/federation/kv/replicate">>, Body)
                    end,
                    Peers
                )
            end)
    end,
    {noreply, State};

handle_cast({intra_pop_version, Ver}, State) ->
    _ = merge_version(Ver),
    {noreply, State};

handle_cast(sync_done, State) ->
    {noreply, State#state{sync_in_flight = false, sync_count = State#state.sync_count + 1}};

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(periodic_sync, #state{sync_in_flight = InFlight} = State) ->
    Interval = maps:get(<<"sync_interval_ms">>, pop_info(), 5000),
    Ref = schedule_sync(Interval),
    ShouldSync = (not InFlight) andalso workerd_rpc_leader:is_local_leader() andalso peers() =/= [],
    case ShouldSync of
        true ->
            Self = self(),
            spawn(fun() ->
                _ = run_full_sync(),
                gen_server:cast(Self, sync_done)
            end),
            {noreply, State#state{sync_ref = Ref, sync_in_flight = true}};
        false ->
            {noreply, State#state{sync_ref = Ref}}
    end;

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    try pg:leave(?PG_SCOPE, ?VERSIONS_GROUP, self()) catch _:_ -> ok end,
    ok.

%%%===================================================================
%%% Internal Helpers
%%%===================================================================

default_pop_info() ->
    #{
        <<"pop_id">> => workerd_rpc_config:pop_id(),
        <<"region">> => workerd_rpc_config:pop_region(),
        <<"priority">> => workerd_rpc_config:pop_priority(),
        <<"public_url">> => workerd_rpc_config:pop_public_url(),
        <<"federation_enabled">> => workerd_rpc_config:federation_enabled(),
        <<"federation_token">> => workerd_rpc_config:federation_token(),
        <<"sync_interval_ms">> => workerd_rpc_config:federation_sync_interval_ms(),
        <<"lease_ttl_ms">> => workerd_rpc_config:federation_lease_ttl_ms()
    }.

seed_peers(PeersList) ->
    lists:foreach(
        fun(P) ->
            Norm = normalize_peer(P),
            ets:insert(?PEERS_TAB, {maps:get(<<"id">>, Norm), Norm})
        end,
        PeersList
    ).

normalize_peer(P) when is_map(P) ->
    Endpoint = string:trim(workerd_rpc_config:to_binary(maps:get(<<"endpoint">>, P, maps:get(endpoint, P, <<>>))), trailing, "/"),
    Id = workerd_rpc_config:to_binary(maps:get(<<"id">>, P, maps:get(id, P, Endpoint))),
    Region = workerd_rpc_config:to_binary(maps:get(<<"region">>, P, maps:get(region, P, <<"unknown">>))),
    Priority = workerd_rpc_config:to_integer(maps:get(<<"priority">>, P, maps:get(priority, P, 100)), 100),
    #{
        <<"id">> => Id,
        <<"region">> => Region,
        <<"endpoint">> => Endpoint,
        <<"priority">> => Priority,
        <<"status">> => maps:get(<<"status">>, P, <<"unknown">>),
        <<"latency_ms">> => maps:get(<<"latency_ms">>, P, 0),
        <<"last_seen_ms">> => maps:get(<<"last_seen_ms">>, P, 0)
    }.

record_peer_health(PeerId, Status, Rtt) ->
    case ets:whereis(?PEERS_TAB) of
        undefined ->
            ok;
        _ ->
            case ets:lookup(?PEERS_TAB, PeerId) of
                [{_, Existing}] ->
                    Now = erlang:system_time(millisecond),
                    LastSeen = case Status of
                        <<"healthy">> -> Now;
                        _ -> maps:get(<<"last_seen_ms">>, Existing, 0)
                    end,
                    Updated = Existing#{
                        <<"status">> => Status,
                        <<"latency_ms">> => Rtt,
                        <<"last_seen_ms">> => LastSeen
                    },
                    ets:insert(?PEERS_TAB, {PeerId, Updated});
                [] ->
                    ok
            end
    end.

normalize_version(V, DefaultOrigin, Hlc) ->
    ScriptName = workerd_rpc_config:to_binary(
        maps:get(<<"script_name">>, V, maps:get(<<"worker">>, V, maps:get(<<"name">>, V, <<>>)))
    ),
    Ns = norm_ns(maps:get(<<"namespace">>, V, <<"default">>)),
    V#{
        <<"script_name">> => ScriptName,
        <<"namespace">> => Ns,
        <<"account_id">> => workerd_rpc_config:to_binary(maps:get(<<"account_id">>, V, <<"default">>)),
        <<"version_id">> => workerd_rpc_config:to_binary(maps:get(<<"version_id">>, V, <<>>)),
        <<"origin_pop">> => workerd_rpc_config:to_binary(maps:get(<<"origin_pop">>, V, DefaultOrigin)),
        <<"deleted">> => maps:get(<<"deleted">>, V, false) =:= true,
        <<"hlc">> => Hlc
    }.

merge_version(Ver) ->
    Key = {maps:get(<<"namespace">>, Ver), maps:get(<<"script_name">>, Ver)},
    RemoteHlc = maps:get(<<"hlc">>, Ver),
    case ets:lookup(?VERSIONS_TAB, Key) of
        [{_, Local}] ->
            LocalHlc = maps:get(<<"hlc">>, Local, #{}),
            case workerd_rpc_hlc:compare(RemoteHlc, LocalHlc) of
                gt ->
                    ets:insert(?VERSIONS_TAB, {Key, Ver}),
                    applied;
                _ ->
                    skipped
            end;
        [] ->
            ets:insert(?VERSIONS_TAB, {Key, Ver}),
            applied
    end.

broadcast_version_intra_pop(Ver) ->
    Members = try pg:get_members(?PG_SCOPE, ?VERSIONS_GROUP) catch _:_ -> [] end,
    lists:foreach(
        fun(Pid) when Pid =/= self() ->
            gen_server:cast(Pid, {intra_pop_version, Ver});
           (_) -> ok
        end,
        Members
    ).

push_versions_to_peers_async(Versions) ->
    case peers() of
        [] ->
            ok;
        Peers ->
            Body = #{<<"versions">> => Versions, <<"origin_pop">> => maps:get(<<"pop_id">>, pop_info())},
            spawn(fun() ->
                lists:foreach(
                    fun(Peer) ->
                        _ = post_peer(Peer, <<"/rpc/v1/federation/versions/replicate">>, Body)
                    end,
                    Peers
                )
            end)
    end.

run_full_sync() ->
    Peers = peers(),
    LocalKvDigest = workerd_rpc_registry:kv_digest(),
    LocalKvEntries = workerd_rpc_registry:kv_export_entries(),
    LocalVerDigests = build_version_digests(),
    LocalVersions = version_list(),
    lists:map(
        fun(Peer) ->
            PeerId = maps:get(<<"id">>, Peer),
            KvRes = case post_peer(Peer, <<"/rpc/v1/federation/kv/sync">>, #{
                <<"digest">> => LocalKvDigest,
                <<"entries">> => LocalKvEntries
            }) of
                {ok, Resp} ->
                    RemoteEntries = maps:get(<<"entries">>, Resp, []),
                    Merged = workerd_rpc_registry:kv_merge_crdt(RemoteEntries),
                    #{<<"ok">> => true, <<"applied">> => maps:get(<<"applied">>, Merged, 0)};
                {error, Reason} ->
                    #{<<"ok">> => false, <<"error">> => workerd_rpc_config:to_binary(Reason)}
            end,
            VerRes = case post_peer(Peer, <<"/rpc/v1/federation/versions/sync">>, #{
                <<"digests">> => LocalVerDigests,
                <<"versions">> => LocalVersions
            }) of
                {ok, VResp} ->
                    Missing = maps:get(<<"missing_versions">>, VResp, []),
                    case Missing of
                        [] -> #{<<"ok">> => true, <<"applied">> => 0};
                        _ ->
                            VMerged = lists:foldl(
                                fun(MV, Acc) ->
                                    Hlc = workerd_rpc_hlc:normalize(maps:get(<<"hlc">>, MV, #{}), <<"remote">>),
                                    Norm = normalize_version(MV, maps:get(<<"origin_pop">>, MV, <<"remote">>), Hlc),
                                    case merge_version(Norm) of
                                        applied -> Acc + 1;
                                        skipped -> Acc
                                    end
                                end,
                                0,
                                Missing
                            ),
                            #{<<"ok">> => true, <<"applied">> => VMerged}
                    end;
                {error, VReason} ->
                    #{<<"ok">> => false, <<"error">> => workerd_rpc_config:to_binary(VReason)}
            end,
            #{<<"peer">> => PeerId, <<"kv">> => KvRes, <<"versions">> => VerRes}
        end,
        Peers
    ).

build_version_digests() ->
    lists:foldl(
        fun(Ver, Acc) ->
            Key = version_digest_key(Ver),
            Acc#{Key => #{
                <<"version_id">> => maps:get(<<"version_id">>, Ver, <<>>),
                <<"hlc">> => maps:get(<<"hlc">>, Ver, #{})
            }}
        end,
        #{},
        version_list()
    ).

version_digest_key(Ver) ->
    Ns = maps:get(<<"namespace">>, Ver, <<"default">>),
    Name = maps:get(<<"script_name">>, Ver, <<>>),
    <<Ns/binary, "/", Name/binary>>.

norm_ns(undefined) -> <<"default">>;
norm_ns(null) -> <<"default">>;
norm_ns(<<>>) -> <<"default">>;
norm_ns(Ns) -> workerd_rpc_config:to_binary(Ns).

schedule_sync(IntervalMs) ->
    erlang:send_after(max(200, IntervalMs), self(), periodic_sync).
