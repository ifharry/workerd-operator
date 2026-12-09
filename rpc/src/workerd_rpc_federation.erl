-module(workerd_rpc_federation).
-behaviour(gen_server).

-export([
    start_link/0,
    pop_info/0,
    peers/0,
    status/0,
    lag_matrix/0,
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
    handle_routing_replicate/1,
    handle_routing_sync/1,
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
    RawPeers = raw_peers(),
    LocalKvDigest = workerd_rpc_registry:kv_digest(),
    LocalVerDigests = build_version_digests(),
    Now = erlang:system_time(millisecond),
    [format_public_peer(P, LocalKvDigest, LocalVerDigests, Now) || P <- RawPeers].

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
    Now = erlang:system_time(millisecond),
    #{
        <<"pop_id">> => maps:get(<<"pop_id">>, Info),
        <<"pop_name">> => maps:get(<<"pop_name">>, Info, maps:get(<<"pop_id">>, Info)),
        <<"region">> => maps:get(<<"region">>, Info),
        <<"coast">> => maps:get(<<"coast">>, Info, <<>>),
        <<"role">> => maps:get(<<"role">>, Info, <<"edge">>),
        <<"priority">> => maps:get(<<"priority">>, Info),
        <<"public_url">> => maps:get(<<"public_url">>, Info),
        <<"anycast_ips">> => maps:get(<<"anycast_ips">>, Info, []),
        <<"single_domain">> => maps:get(<<"single_domain">>, Info, <<>>),
        <<"simulated_wan_rtt_ms">> => maps:get(<<"simulated_wan_rtt_ms">>, Info, 0),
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
        <<"active_workers">> => workerd_rpc_registry:route_count(),
        <<"storage_backends">> => workerd_rpc_config:storage_backends(),
        <<"server_time_ms">> => Now
    }.

lag_matrix() ->
    Info = pop_info(),
    LeaderStatus = workerd_rpc_leader:status(),
    GlobalLeaderPop = maps:get(<<"global_leader_pop">>, LeaderStatus, <<>>),
    Now = erlang:system_time(millisecond),
    LocalKvDigest = workerd_rpc_registry:kv_digest(),
    LocalVerDigests = build_version_digests(),
    KvStats = workerd_rpc_registry:kv_stats(),
    LagPeers = [
        begin
            Pub = format_public_peer(P, LocalKvDigest, LocalVerDigests, Now),
            PeerId = maps:get(<<"pop_id">>, Pub),
            Pub#{<<"is_global_leader">> => (PeerId =:= GlobalLeaderPop)}
        end
        || P <- raw_peers()
    ],
    #{
        <<"pop_id">> => maps:get(<<"pop_id">>, Info),
        <<"pop_name">> => maps:get(<<"pop_name">>, Info, maps:get(<<"pop_id">>, Info)),
        <<"region">> => maps:get(<<"region">>, Info),
        <<"coast">> => maps:get(<<"coast">>, Info, <<>>),
        <<"role">> => maps:get(<<"role">>, Info, <<"edge">>),
        <<"anycast_ips">> => maps:get(<<"anycast_ips">>, Info, []),
        <<"single_domain">> => maps:get(<<"single_domain">>, Info, <<>>),
        <<"is_global_leader">> => maps:get(<<"is_global_leader">>, LeaderStatus),
        <<"global_leader_pop">> => GlobalLeaderPop,
        <<"global_term">> => maps:get(<<"global_term">>, LeaderStatus),
        <<"local_leader">> => maps:get(<<"local_leader">>, LeaderStatus),
        <<"is_local_leader">> => maps:get(<<"is_local_leader">>, LeaderStatus),
        <<"local_term">> => maps:get(<<"local_term">>, LeaderStatus),
        <<"measured_at_ms">> => Now,
        <<"kv_keys">> => maps:get(<<"entries">>, KvStats, 0),
        <<"replicated_versions">> => version_count(),
        <<"active_workers">> => workerd_rpc_registry:route_count(),
        <<"storage_backends">> => workerd_rpc_config:storage_backends(),
        <<"peers">> => LagPeers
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
    Res = workerd_rpc_registry:kv_merge_crdt(Entries),
    Res#{<<"server_time_ms">> => erlang:system_time(millisecond)}.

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
        <<"digest">> => workerd_rpc_registry:kv_digest(),
        <<"server_time_ms">> => erlang:system_time(millisecond)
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
    Res = gen_server:call(?MODULE, {merge_versions, Versions}),
    Res#{<<"server_time_ms">> => erlang:system_time(millisecond)}.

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
        <<"digests">> => build_version_digests(),
        <<"server_time_ms">> => erlang:system_time(millisecond)
    }.

handle_routing_replicate(Payload) when is_map(Payload) ->
    Domains = case maps:get(<<"custom_domains">>, Payload, []) of
        DL when is_list(DL) -> DL;
        _ -> []
    end,
    Routes = case maps:get(<<"custom_routes">>, Payload, []) of
        RL when is_list(RL) -> RL;
        _ -> []
    end,
    DRes = case Domains of
        [] -> #{<<"applied">> => 0, <<"skipped">> => 0};
        _ -> workerd_rpc_registry:domain_merge_crdt(Domains)
    end,
    RRes = case Routes of
        [] -> #{<<"applied">> => 0, <<"skipped">> => 0};
        _ -> workerd_rpc_registry:route_pattern_merge_crdt(Routes)
    end,
    #{
        <<"domains">> => DRes,
        <<"routes">> => RRes,
        <<"applied">> => maps:get(<<"applied">>, DRes, 0) + maps:get(<<"applied">>, RRes, 0),
        <<"skipped">> => maps:get(<<"skipped">>, DRes, 0) + maps:get(<<"skipped">>, RRes, 0),
        <<"server_time_ms">> => erlang:system_time(millisecond)
    }.

handle_routing_sync(Payload) when is_map(Payload) ->
    MergeRes = handle_routing_replicate(Payload),
    MergeRes#{
        <<"custom_domains">> => workerd_rpc_registry:domain_export_all(),
        <<"custom_routes">> => workerd_rpc_registry:route_pattern_export_all(),
        <<"server_time_ms">> => erlang:system_time(millisecond)
    }.

post_peer(Peer, Path, BodyMap) ->
    Endpoint = string:trim(workerd_rpc_config:to_binary(maps:get(<<"endpoint">>, Peer, <<>>)), trailing, "/"),
    PeerId = workerd_rpc_config:to_binary(maps:get(<<"id">>, Peer, Endpoint)),
    Url = binary_to_list(<<Endpoint/binary, Path/binary>>),
    Info = pop_info(),
    Token = maps:get(<<"federation_token">>, Info, workerd_rpc_config:federation_token()),
    SimWanRtt = max(0, workerd_rpc_config:to_integer(
        maps:get(<<"simulated_wan_rtt_ms">>, Info, workerd_rpc_config:simulated_wan_rtt_ms()),
        0
    )),
    BaseHeaders = [{"content-type", "application/json"}],
    Headers = case Token of
        <<>> -> BaseHeaders;
        T -> [{"x-workerd-federation-token", binary_to_list(T)} | BaseHeaders]
    end,
    Payload = workerd_rpc_config:json_encode(BodyMap),
    WallBefore = erlang:system_time(millisecond),
    MonoBefore = erlang:monotonic_time(millisecond),
    HttpOpts = [{timeout, 2500}, {connect_timeout, 1500}],
    Res = httpc:request(post, {Url, Headers, "application/json", Payload}, HttpOpts, [{body_format, binary}]),
    MonoAfter = erlang:monotonic_time(millisecond),
    WallAfter = erlang:system_time(millisecond),
    RawRtt = max(0, MonoAfter - MonoBefore),
    case SimWanRtt > 0 of
        true -> timer:sleep(min(SimWanRtt, 200));
        false -> ok
    end,
    EffectiveRtt = RawRtt + SimWanRtt,
    LocalMidWall = (WallBefore + WallAfter) div 2,
    case Res of
        {ok, {{_Vsn, Status, _Reason}, _RespHdrs, RespBody}} when Status >= 200, Status < 300 ->
            Decoded = case workerd_rpc_config:json_decode(RespBody) of
                {ok, Map} when is_map(Map) -> Map;
                _ -> #{}
            end,
            DriftOpt = compute_hlc_drift(Decoded, LocalMidWall),
            record_peer_health(PeerId, <<"healthy">>, EffectiveRtt, DriftOpt),
            {ok, Decoded};
        {ok, {{_Vsn, Status, _Reason}, _RespHdrs, RespBody}} ->
            record_peer_health(PeerId, <<"degraded">>, EffectiveRtt, undefined),
            {error, {http_status, Status, RespBody}};
        {error, Reason} ->
            record_peer_health(PeerId, <<"unreachable">>, EffectiveRtt, undefined),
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

    SyncInterval = maps:get(<<"sync_interval_ms">>, Info, 5000),
    InitialDelay = case raw_peers() of
        [] -> SyncInterval;
        _ -> min(1000, SyncInterval)
    end,
    SyncRef = schedule_sync(InitialDelay),
    {ok, #state{
        sync_ref = SyncRef,
        sync_in_flight = false,
        sync_count = 0,
        hlc = workerd_rpc_hlc:zero(maps:get(<<"pop_id">>, Info))
    }}.

handle_call(get_sync_count, _From, #state{sync_count = C} = State) ->
    {reply, C, State};

handle_call({update_peer_metrics, PeerId, UpdateFun}, _From, State) ->
    apply_peer_update(PeerId, UpdateFun),
    {reply, ok, State};

handle_call({configure, Params}, _From, State) ->
    OldInfo = pop_info(),
    OldPopId = maps:get(<<"pop_id">>, OldInfo),
    OldPopName = maps:get(<<"pop_name">>, OldInfo, OldPopId),
    NewPopId = workerd_rpc_config:to_binary(maps:get(<<"pop_id">>, Params, OldPopId)),
    NewPopName = case maps:get(<<"pop_name">>, Params, maps:get(<<"name">>, Params, undefined)) of
        undefined ->
            case OldPopName =:= OldPopId of
                true -> NewPopId;
                false -> OldPopName
            end;
        <<>> ->
            NewPopId;
        PN ->
            workerd_rpc_config:to_binary(PN)
    end,
    NewRegion = workerd_rpc_config:to_binary(maps:get(<<"region">>, Params, maps:get(<<"region">>, OldInfo))),
    NewCoast = string:lowercase(workerd_rpc_config:to_binary(
        maps:get(<<"coast">>, Params, maps:get(<<"pop_coast">>, Params, maps:get(<<"coast">>, OldInfo, <<>>)))
    )),
    NewRole = normalize_role(
        maps:get(<<"role">>, Params, maps:get(<<"pop_role">>, Params, maps:get(<<"role">>, OldInfo, <<"edge">>)))
    ),
    NewPrio = workerd_rpc_config:to_integer(maps:get(<<"priority">>, Params, maps:get(<<"priority">>, OldInfo)), 100),
    NewPubUrl = workerd_rpc_config:to_binary(maps:get(<<"public_url">>, Params, maps:get(<<"public_url">>, OldInfo))),
    NewAnycastIps = case maps:get(<<"anycast_ips">>, Params, undefined) of
        undefined -> maps:get(<<"anycast_ips">>, OldInfo, []);
        RawIps -> parse_anycast_ips(RawIps)
    end,
    NewSingleDomain = workerd_rpc_config:to_binary(
        maps:get(<<"single_domain">>, Params, maps:get(<<"anycast_domain">>, Params, maps:get(<<"single_domain">>, OldInfo, <<>>)))
    ),
    NewSimRtt = max(0, workerd_rpc_config:to_integer(
        maps:get(<<"simulated_wan_rtt_ms">>, Params, maps:get(<<"simulated_wan_rtt_ms">>, OldInfo, 0)),
        0
    )),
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
        _ -> raw_peers() =/= []
    end,
    NewInfo = #{
        <<"pop_id">> => NewPopId,
        <<"pop_name">> => NewPopName,
        <<"region">> => NewRegion,
        <<"coast">> => NewCoast,
        <<"role">> => NewRole,
        <<"priority">> => NewPrio,
        <<"public_url">> => NewPubUrl,
        <<"anycast_ips">> => NewAnycastIps,
        <<"single_domain">> => NewSingleDomain,
        <<"simulated_wan_rtt_ms">> => NewSimRtt,
        <<"federation_enabled">> => FedEnabled,
        <<"federation_token">> => NewToken,
        <<"sync_interval_ms">> => NewSyncMs,
        <<"lease_ttl_ms">> => NewLeaseMs
    },
    persistent_term:put(?POP_INFO_KEY, NewInfo),
    workerd_rpc_leader:peers_updated(),
    {reply, #{<<"configured">> => true, <<"pop_id">> => NewPopId, <<"peers">> => length(raw_peers())}, State};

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
    case raw_peers() of
        [] ->
            ok;
        Peers ->
            Body = #{<<"entries">> => WireEntries, <<"origin_pop">> => maps:get(<<"pop_id">>, pop_info())},
            spawn(fun() ->
                lists:foreach(
                    fun(Peer) ->
                        PeerId = maps:get(<<"id">>, Peer),
                        case post_peer(Peer, <<"/rpc/v1/federation/kv/replicate">>, Body) of
                            {ok, _Resp} ->
                                record_peer_kv_pushed(PeerId, WireEntries);
                            _ ->
                                ok
                        end
                    end,
                    Peers
                )
            end)
    end,
    {noreply, State};

handle_cast({replicate_routing, Domains, CustomRoutes}, State) ->
    case raw_peers() of
        [] ->
            ok;
        Peers ->
            Body = #{
                <<"custom_domains">> => Domains,
                <<"custom_routes">> => CustomRoutes,
                <<"origin_pop">> => maps:get(<<"pop_id">>, pop_info())
            },
            spawn(fun() ->
                lists:foreach(
                    fun(Peer) ->
                        _ = post_peer(Peer, <<"/rpc/v1/federation/routing/replicate">>, Body),
                        ok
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
    ShouldSync = (not InFlight) andalso workerd_rpc_leader:is_local_leader() andalso raw_peers() =/= [],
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
        <<"pop_name">> => workerd_rpc_config:pop_name(),
        <<"region">> => workerd_rpc_config:pop_region(),
        <<"coast">> => workerd_rpc_config:pop_coast(),
        <<"role">> => workerd_rpc_config:pop_role(),
        <<"priority">> => workerd_rpc_config:pop_priority(),
        <<"public_url">> => workerd_rpc_config:pop_public_url(),
        <<"anycast_ips">> => workerd_rpc_config:anycast_ips(),
        <<"single_domain">> => workerd_rpc_config:anycast_domain(),
        <<"simulated_wan_rtt_ms">> => workerd_rpc_config:simulated_wan_rtt_ms(),
        <<"federation_enabled">> => workerd_rpc_config:federation_enabled(),
        <<"federation_token">> => workerd_rpc_config:federation_token(),
        <<"sync_interval_ms">> => workerd_rpc_config:federation_sync_interval_ms(),
        <<"lease_ttl_ms">> => workerd_rpc_config:federation_lease_ttl_ms()
    }.

raw_peers() ->
    case ets:whereis(?PEERS_TAB) of
        undefined -> [];
        _ ->
            List = [P || {_Id, P} <- ets:tab2list(?PEERS_TAB)],
            lists:sort(fun(A, B) -> maps:get(<<"id">>, A, <<>>) =< maps:get(<<"id">>, B, <<>>) end, List)
    end.

seed_peers(PeersList) ->
    lists:foreach(
        fun(P) ->
            Norm = normalize_peer(P),
            ets:insert(?PEERS_TAB, {maps:get(<<"id">>, Norm), Norm})
        end,
        PeersList
    ).

normalize_peer(P) when is_map(P) ->
    Endpoint = string:trim(workerd_rpc_config:to_binary(
        maps:get(<<"endpoint">>, P, maps:get(endpoint, P, maps:get(<<"url">>, P, <<>>)))
    ), trailing, "/"),
    Id = workerd_rpc_config:to_binary(
        maps:get(<<"id">>, P, maps:get(id, P, maps:get(<<"pop_id">>, P, Endpoint)))
    ),
    Region = workerd_rpc_config:to_binary(maps:get(<<"region">>, P, maps:get(region, P, <<"unknown">>))),
    Priority = workerd_rpc_config:to_integer(maps:get(<<"priority">>, P, maps:get(priority, P, 100)), 100),
    Rtt = workerd_rpc_config:to_integer(maps:get(<<"rtt_ms">>, P, maps:get(<<"latency_ms">>, P, 0)), 0),
    #{
        <<"id">> => Id,
        <<"region">> => Region,
        <<"endpoint">> => Endpoint,
        <<"priority">> => Priority,
        <<"status">> => maps:get(<<"status">>, P, <<"unknown">>),
        <<"rtt_ms">> => Rtt,
        <<"latency_ms">> => Rtt,
        <<"hlc_drift_ms">> => workerd_rpc_config:to_integer(maps:get(<<"hlc_drift_ms">>, P, 0), 0),
        <<"last_seen_ms">> => workerd_rpc_config:to_integer(maps:get(<<"last_seen_ms">>, P, 0), 0),
        <<"last_kv_sync_ms">> => workerd_rpc_config:to_integer(maps:get(<<"last_kv_sync_ms">>, P, 0), 0),
        <<"last_version_sync_ms">> => workerd_rpc_config:to_integer(maps:get(<<"last_version_sync_ms">>, P, 0), 0),
        <<"last_kv_digest">> => workerd_rpc_config:ensure_map(maps:get(<<"last_kv_digest">>, P, #{})),
        <<"last_version_digests">> => workerd_rpc_config:ensure_map(maps:get(<<"last_version_digests">>, P, #{}))
    }.

format_public_peer(P, LocalKvDigest, LocalVerDigests, Now) ->
    Id = maps:get(<<"id">>, P, <<>>),
    Region = maps:get(<<"region">>, P, <<"unknown">>),
    Endpoint = maps:get(<<"endpoint">>, P, <<>>),
    Status = maps:get(<<"status">>, P, <<"unknown">>),
    RttMs = maps:get(<<"rtt_ms">>, P, maps:get(<<"latency_ms">>, P, 0)),
    HlcDriftMs = maps:get(<<"hlc_drift_ms">>, P, 0),
    LastSeenMs = maps:get(<<"last_seen_ms">>, P, 0),
    LastKvSyncMs = maps:get(<<"last_kv_sync_ms">>, P, 0),
    LastVerSyncMs = maps:get(<<"last_version_sync_ms">>, P, 0),
    LastSyncMs = max(LastKvSyncMs, LastVerSyncMs),
    PeerKvDigest = workerd_rpc_config:ensure_map(maps:get(<<"last_kv_digest">>, P, #{})),
    PeerVerDigests = workerd_rpc_config:ensure_map(maps:get(<<"last_version_digests">>, P, #{})),
    {KvPendingKeys, KvLagMs} = compute_kv_lag(LocalKvDigest, PeerKvDigest, Now),
    {MissingVersions, VersionLagMs} = compute_version_lag(LocalVerDigests, PeerVerDigests, Now),
    VersionParity = (MissingVersions =:= 0) andalso (Status =/= <<"unreachable">>),
    #{
        <<"id">> => Id,
        <<"pop_id">> => Id,
        <<"region">> => Region,
        <<"endpoint">> => Endpoint,
        <<"url">> => Endpoint,
        <<"priority">> => maps:get(<<"priority">>, P, 100),
        <<"status">> => Status,
        <<"rtt_ms">> => RttMs,
        <<"latency_ms">> => RttMs,
        <<"hlc_drift_ms">> => HlcDriftMs,
        <<"kv_lag_ms">> => KvLagMs,
        <<"kv_pending_keys">> => KvPendingKeys,
        <<"last_kv_sync_ms">> => LastKvSyncMs,
        <<"version_lag_ms">> => VersionLagMs,
        <<"version_parity">> => VersionParity,
        <<"missing_versions">> => MissingVersions,
        <<"last_version_sync_ms">> => LastVerSyncMs,
        <<"last_sync_ms">> => LastSyncMs,
        <<"last_seen_ms">> => LastSeenMs
    }.

compute_kv_lag(LocalDigest, PeerDigest, Now) ->
    {LocalPending, MinLocalWall} = maps:fold(
        fun(Key, LocalHlc, {Cnt, MinW}) ->
            case maps:get(Key, PeerDigest, undefined) of
                undefined ->
                    {Cnt + 1, min_wall_ms(MinW, hlc_wall_ms(LocalHlc, Now))};
                PeerHlc ->
                    case workerd_rpc_hlc:compare(LocalHlc, PeerHlc) of
                        gt -> {Cnt + 1, min_wall_ms(MinW, hlc_wall_ms(LocalHlc, Now))};
                        _ -> {Cnt, MinW}
                    end
            end
        end,
        {0, undefined},
        LocalDigest
    ),
    {TotalPending, MinWall} = maps:fold(
        fun(Key, PeerHlc, {Cnt, MinW}) ->
            case maps:get(Key, LocalDigest, undefined) of
                undefined ->
                    {Cnt + 1, min_wall_ms(MinW, hlc_wall_ms(PeerHlc, Now))};
                LocalHlc ->
                    case workerd_rpc_hlc:compare(PeerHlc, LocalHlc) of
                        gt -> {Cnt + 1, min_wall_ms(MinW, hlc_wall_ms(PeerHlc, Now))};
                        _ -> {Cnt, MinW}
                    end
            end
        end,
        {LocalPending, MinLocalWall},
        PeerDigest
    ),
    case TotalPending of
        0 -> {0, 0};
        _ -> {TotalPending, max(1, Now - min_wall_default(MinWall, Now))}
    end.

compute_version_lag(LocalDigests, PeerDigests, Now) ->
    {LocalMissing, MinLocalWall} = maps:fold(
        fun(Key, LocalInfo, {Cnt, MinW}) ->
            LocalHlc = maps:get(<<"hlc">>, LocalInfo, #{}),
            case maps:get(Key, PeerDigests, undefined) of
                undefined ->
                    {Cnt + 1, min_wall_ms(MinW, hlc_wall_ms(LocalHlc, Now))};
                PeerInfo when is_map(PeerInfo) ->
                    PeerHlc = maps:get(<<"hlc">>, PeerInfo, #{}),
                    case workerd_rpc_hlc:compare(LocalHlc, PeerHlc) of
                        gt -> {Cnt + 1, min_wall_ms(MinW, hlc_wall_ms(LocalHlc, Now))};
                        _ -> {Cnt, MinW}
                    end;
                _ ->
                    {Cnt + 1, min_wall_ms(MinW, hlc_wall_ms(LocalHlc, Now))}
            end
        end,
        {0, undefined},
        LocalDigests
    ),
    {TotalMissing, MinWall} = maps:fold(
        fun(Key, PeerInfo, {Cnt, MinW}) when is_map(PeerInfo) ->
            PeerHlc = maps:get(<<"hlc">>, PeerInfo, #{}),
            case maps:get(Key, LocalDigests, undefined) of
                undefined ->
                    {Cnt + 1, min_wall_ms(MinW, hlc_wall_ms(PeerHlc, Now))};
                LocalInfo when is_map(LocalInfo) ->
                    LocalHlc = maps:get(<<"hlc">>, LocalInfo, #{}),
                    case workerd_rpc_hlc:compare(PeerHlc, LocalHlc) of
                        gt -> {Cnt + 1, min_wall_ms(MinW, hlc_wall_ms(PeerHlc, Now))};
                        _ -> {Cnt, MinW}
                    end;
                _ ->
                    {Cnt + 1, min_wall_ms(MinW, hlc_wall_ms(PeerHlc, Now))}
            end;
           (_, _, Acc) ->
            Acc
        end,
        {LocalMissing, MinLocalWall},
        PeerDigests
    ),
    case TotalMissing of
        0 -> {0, 0};
        _ -> {TotalMissing, max(1, Now - min_wall_default(MinWall, Now))}
    end.

hlc_wall_ms(Hlc, Default) when is_map(Hlc) ->
    case workerd_rpc_config:to_integer(maps:get(<<"wall_ms">>, Hlc, 0), 0) of
        W when W > 0 -> W;
        _ -> Default
    end;
hlc_wall_ms(_, Default) ->
    Default.

min_wall_ms(undefined, W) -> W;
min_wall_ms(A, B) -> min(A, B).

min_wall_default(undefined, Default) -> Default;
min_wall_default(W, _Default) -> W.

compute_hlc_drift(#{<<"server_time_ms">> := ServerTime}, LocalMidWall) when is_integer(ServerTime), ServerTime > 0 ->
    ServerTime - LocalMidWall;
compute_hlc_drift(_, _LocalMidWall) ->
    undefined.

update_peer_metrics(PeerId, UpdateFun) ->
    case whereis(?MODULE) of
        undefined ->
            ok;
        Self when Self =:= self() ->
            apply_peer_update(PeerId, UpdateFun);
        _Pid ->
            try gen_server:call(?MODULE, {update_peer_metrics, PeerId, UpdateFun}, 5000)
            catch _:_ -> ok
            end
    end.

apply_peer_update(PeerId, UpdateFun) ->
    case ets:whereis(?PEERS_TAB) of
        undefined ->
            ok;
        _ ->
            case ets:lookup(?PEERS_TAB, PeerId) of
                [{_, Existing}] ->
                    ets:insert(?PEERS_TAB, {PeerId, UpdateFun(Existing)});
                [] ->
                    ok
            end
    end.

record_peer_health(PeerId, Status, Rtt, DriftOpt) ->
    Now = erlang:system_time(millisecond),
    update_peer_metrics(PeerId, fun(Existing) ->
        LastSeen = case Status of
            <<"healthy">> -> Now;
            _ -> maps:get(<<"last_seen_ms">>, Existing, 0)
        end,
        Drift = case DriftOpt of
            undefined -> maps:get(<<"hlc_drift_ms">>, Existing, 0);
            D -> D
        end,
        Existing#{
            <<"status">> => Status,
            <<"rtt_ms">> => Rtt,
            <<"latency_ms">> => Rtt,
            <<"hlc_drift_ms">> => Drift,
            <<"last_seen_ms">> => LastSeen
        }
    end).

record_peer_kv_pushed(PeerId, WireEntries) ->
    Now = erlang:system_time(millisecond),
    update_peer_metrics(PeerId, fun(Existing) ->
        PrevDigest = workerd_rpc_config:ensure_map(maps:get(<<"last_kv_digest">>, Existing, #{})),
        NewDigest = lists:foldl(
            fun(Entry, Acc) when is_map(Entry) ->
                Ns = norm_ns(maps:get(<<"namespace">>, Entry, <<"default">>)),
                Key = workerd_rpc_config:to_binary(maps:get(<<"key">>, Entry, <<>>)),
                Hlc = maps:get(<<"hlc">>, Entry, #{}),
                case Key of
                    <<>> -> Acc;
                    _ ->
                        DKey = <<Ns/binary, "\0", Key/binary>>,
                        case maps:get(DKey, Acc, undefined) of
                            undefined -> Acc#{DKey => Hlc};
                            OldHlc ->
                                case workerd_rpc_hlc:compare(Hlc, OldHlc) of
                                    gt -> Acc#{DKey => Hlc};
                                    _ -> Acc
                                end
                        end
                end;
               (_, Acc) -> Acc
            end,
            PrevDigest,
            WireEntries
        ),
        Existing#{
            <<"last_kv_digest">> => NewDigest,
            <<"last_kv_sync_ms">> => Now
        }
    end).

record_peer_kv_synced(PeerId, RemoteDigest) when is_map(RemoteDigest) ->
    Now = erlang:system_time(millisecond),
    update_peer_metrics(PeerId, fun(Existing) ->
        Existing#{
            <<"last_kv_digest">> => RemoteDigest,
            <<"last_kv_sync_ms">> => Now
        }
    end);
record_peer_kv_synced(PeerId, _) ->
    Now = erlang:system_time(millisecond),
    update_peer_metrics(PeerId, fun(Existing) ->
        Existing#{<<"last_kv_sync_ms">> => Now}
    end).

record_peer_versions_pushed(PeerId, Versions) ->
    Now = erlang:system_time(millisecond),
    update_peer_metrics(PeerId, fun(Existing) ->
        PrevDigests = workerd_rpc_config:ensure_map(maps:get(<<"last_version_digests">>, Existing, #{})),
        NewDigests = lists:foldl(
            fun(Ver, Acc) when is_map(Ver) ->
                Key = version_digest_key(Ver),
                Hlc = maps:get(<<"hlc">>, Ver, #{}),
                Entry = #{<<"version_id">> => maps:get(<<"version_id">>, Ver, <<>>), <<"hlc">> => Hlc},
                case maps:get(Key, Acc, undefined) of
                    undefined -> Acc#{Key => Entry};
                    OldInfo when is_map(OldInfo) ->
                        case workerd_rpc_hlc:compare(Hlc, maps:get(<<"hlc">>, OldInfo, #{})) of
                            gt -> Acc#{Key => Entry};
                            _ -> Acc
                        end;
                    _ -> Acc#{Key => Entry}
                end;
               (_, Acc) -> Acc
            end,
            PrevDigests,
            Versions
        ),
        Existing#{
            <<"last_version_digests">> => NewDigests,
            <<"last_version_sync_ms">> => Now
        }
    end).

record_peer_versions_synced(PeerId, RemoteDigests) when is_map(RemoteDigests) ->
    Now = erlang:system_time(millisecond),
    update_peer_metrics(PeerId, fun(Existing) ->
        Existing#{
            <<"last_version_digests">> => RemoteDigests,
            <<"last_version_sync_ms">> => Now
        }
    end);
record_peer_versions_synced(PeerId, _) ->
    Now = erlang:system_time(millisecond),
    update_peer_metrics(PeerId, fun(Existing) ->
        Existing#{<<"last_version_sync_ms">> => Now}
    end).

normalize_role(Raw) ->
    case string:lowercase(string:trim(workerd_rpc_config:to_binary(Raw))) of
        <<"primary_ingress">> -> <<"primary_ingress">>;
        <<"edge">> -> <<"edge">>;
        <<>> -> <<"edge">>;
        Other -> Other
    end.

parse_anycast_ips(Bin) when is_binary(Bin) ->
    [P || P <- [string:trim(X) || X <- binary:split(Bin, <<",">>, [global])], P =/= <<>>];
parse_anycast_ips(List) when is_list(List) ->
    case io_lib:printable_unicode_list(List) of
        true -> parse_anycast_ips(unicode:characters_to_binary(List));
        false -> [B || Item <- List, B <- [string:trim(workerd_rpc_config:to_binary(Item))], B =/= <<>>]
    end;
parse_anycast_ips(_) ->
    [].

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
    case raw_peers() of
        [] ->
            ok;
        Peers ->
            Body = #{<<"versions">> => Versions, <<"origin_pop">> => maps:get(<<"pop_id">>, pop_info())},
            spawn(fun() ->
                lists:foreach(
                    fun(Peer) ->
                        PeerId = maps:get(<<"id">>, Peer),
                        case post_peer(Peer, <<"/rpc/v1/federation/versions/replicate">>, Body) of
                            {ok, _Resp} ->
                                record_peer_versions_pushed(PeerId, Versions);
                            _ ->
                                ok
                        end
                    end,
                    Peers
                )
            end)
    end.

run_full_sync() ->
    Peers = raw_peers(),
    LocalKvDigest = workerd_rpc_registry:kv_digest(),
    LocalKvEntries = workerd_rpc_registry:kv_export_entries(),
    LocalVerDigests = build_version_digests(),
    LocalVersions = version_list(),
    LocalDomains = workerd_rpc_registry:domain_export_all(),
    LocalCustomRoutes = workerd_rpc_registry:route_pattern_export_all(),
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
                    record_peer_kv_synced(PeerId, maps:get(<<"digest">>, Resp, undefined)),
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
                    VMerged = case Missing of
                        [] -> 0;
                        _ ->
                            lists:foldl(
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
                            )
                    end,
                    record_peer_versions_synced(PeerId, maps:get(<<"digests">>, VResp, undefined)),
                    #{<<"ok">> => true, <<"applied">> => VMerged};
                {error, VReason} ->
                    #{<<"ok">> => false, <<"error">> => workerd_rpc_config:to_binary(VReason)}
            end,
            RoutingRes = case post_peer(Peer, <<"/rpc/v1/federation/routing/sync">>, #{
                <<"custom_domains">> => LocalDomains,
                <<"custom_routes">> => LocalCustomRoutes
            }) of
                {ok, RResp} ->
                    RDomains = maps:get(<<"custom_domains">>, RResp, []),
                    RRoutes = maps:get(<<"custom_routes">>, RResp, []),
                    DM = case RDomains of
                        [] -> #{<<"applied">> => 0};
                        _ -> workerd_rpc_registry:domain_merge_crdt(RDomains)
                    end,
                    RM = case RRoutes of
                        [] -> #{<<"applied">> => 0};
                        _ -> workerd_rpc_registry:route_pattern_merge_crdt(RRoutes)
                    end,
                    #{<<"ok">> => true, <<"applied">> => maps:get(<<"applied">>, DM, 0) + maps:get(<<"applied">>, RM, 0)};
                {error, RReason} ->
                    #{<<"ok">> => false, <<"error">> => workerd_rpc_config:to_binary(RReason)}
            end,
            #{<<"peer">> => PeerId, <<"kv">> => KvRes, <<"versions">> => VerRes, <<"routing">> => RoutingRes}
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
