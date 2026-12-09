-module(workerd_rpc_federation_tests).
-include_lib("eunit/include/eunit.hrl").

%%%===================================================================
%%% 1. Intra-POP Automated Leader Election & Failover (2-node Erlang peer)
%%%===================================================================

intra_pop_leader_failover_test_() ->
    {timeout, 30,
     fun() ->
         ?assertNotEqual(nonode@nohost, node()),
         _ = application:load(workerd_rpc),
         application:set_env(workerd_rpc, tcp_port, 0),
         application:set_env(workerd_rpc, http_port, 0),
         application:set_env(workerd_rpc, auth_token, <<>>),
         application:set_env(workerd_rpc, federation_peers, []),
         {ok, _} = application:ensure_all_started(workerd_rpc),

         EbinDir = filename:absname(filename:dirname(code:which(workerd_rpc_app))),
         CookieStr = atom_to_list(erlang:get_cookie()),
         %% Choose a lexicographically smaller node name ("aaa_...") so the peer wins intra-POP leadership first!
         PeerName = list_to_atom("aaa_leader_" ++ integer_to_list(erlang:unique_integer([positive]))),
         {ok, PeerPid, PeerNode} = peer:start_link(#{
             name => PeerName,
             args => ["-setcookie", CookieStr, "-pa", EbinDir]
         }),
         try
             _ = erpc:call(PeerNode, application, load, [workerd_rpc]),
             ok = erpc:call(PeerNode, application, set_env, [workerd_rpc, tcp_port, 0]),
             ok = erpc:call(PeerNode, application, set_env, [workerd_rpc, http_port, 0]),
             ok = erpc:call(PeerNode, application, set_env, [workerd_rpc, auth_token, <<>>]),
             ok = erpc:call(PeerNode, application, set_env, [workerd_rpc, federation_peers, []]),
             {ok, _} = erpc:call(PeerNode, application, ensure_all_started, [workerd_rpc]),

             PeerNodeBin = atom_to_binary(PeerNode, utf8),
             %% Both nodes converge on PeerNode as intra-POP leader
             ok = wait_until(fun() ->
                 workerd_rpc_leader:local_leader() =:= PeerNodeBin andalso
                 workerd_rpc_leader:is_local_leader() =:= false andalso
                 erpc:call(PeerNode, workerd_rpc_leader, is_local_leader, []) =:= true
             end, 3000),
             TermBefore = maps:get(<<"local_term">>, workerd_rpc_leader:status()),

             %% Crash/stop the elected intra-POP leader -> immediate sub-second failover to local node!
             ok = peer:stop(PeerPid),
             MyNodeBin = atom_to_binary(node(), utf8),
             ok = wait_until(fun() ->
                 workerd_rpc_leader:local_leader() =:= MyNodeBin andalso
                 workerd_rpc_leader:is_local_leader() =:= true
             end, 3000),
             TermAfter = maps:get(<<"local_term">>, workerd_rpc_leader:status()),
             ?assert(TermAfter > TermBefore)
         after
             try peer:stop(PeerPid) catch _:_ -> ok end,
             application:stop(workerd_rpc)
         end
     end}.

%%%===================================================================
%%% 2. Real 2-POP Multi-Cluster Federation (WAN HTTP Only!)
%%%    Tests:
%%%    - Global Leader Election + Federation Token Auth
%%%    - Shared Worker Version Replication (both directions)
%%%    - Eventually-Consistent KV (HLC + LWW CRDT + Tombstones)
%%%    - Simulated Network Partition + Conflicting Writes + Anti-Entropy Heal
%%%    - Automated Global Leader Failover (step-down & hard POP crash)
%%%===================================================================

multi_pop_federation_test_() ->
    {timeout, 45,
     fun() ->
         ?assertNotEqual(nonode@nohost, node()),
         EbinDir = filename:absname(filename:dirname(code:which(workerd_rpc_app))),
         CookieStr = atom_to_list(erlang:get_cookie()),
         FedToken = <<"fed-secret-p4">>,

         %% Spawn two completely independent POPs using SEPARATE cookies from each other (wait: peer connects to test runner,
         %% so we pass -connect_all false on both POPs so POP-East and POP-West NEVER connect via Erlang distribution!)
         EastName = list_to_atom("pop_east_" ++ integer_to_list(erlang:unique_integer([positive]))),
         WestName = list_to_atom("pop_west_" ++ integer_to_list(erlang:unique_integer([positive]))),
         {ok, EastPid, EastNode} = peer:start_link(#{
             name => EastName,
             args => ["-setcookie", CookieStr, "-connect_all", "false", "-pa", EbinDir]
         }),
         {ok, WestPid, WestNode} = peer:start_link(#{
             name => WestName,
             args => ["-setcookie", CookieStr, "-connect_all", "false", "-pa", EbinDir]
         }),
         try
             EastPort = start_pop_node(EastNode, <<"pop-east">>, <<"us-east">>, 100, FedToken),
             WestPort = start_pop_node(WestNode, <<"pop-west">>, <<"us-west">>, 90, FedToken),

             %% Confirm POP-East and POP-West are NOT connected by Erlang distribution (WAN HTTP only!)
             ?assertNot(lists:member(WestNode, erpc:call(EastNode, erlang, nodes, []))),
             ?assertNot(lists:member(EastNode, erpc:call(WestNode, erlang, nodes, []))),

             EastUrl = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [EastPort])),
             WestUrl = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [WestPort])),

             %% Verify federation auth rejects missing token on /rpc/v1/federation/status
             {ok, {{_, 401, _}, _, _}} = httpc:request(
                 get,
                 {binary_to_list(<<EastUrl/binary, "/rpc/v1/federation/status">>), []},
                 [{timeout, 2000}],
                 [{body_format, binary}]
             ),

             %% Wire federation peers bidirectionally
             _ = erpc:call(EastNode, workerd_rpc_federation, configure, [#{
                 <<"pop_id">> => <<"pop-east">>,
                 <<"region">> => <<"us-east">>,
                 <<"priority">> => 100,
                 <<"federation_token">> => FedToken,
                 <<"sync_interval_ms">> => 300,
                 <<"lease_ttl_ms">> => 900,
                 <<"peers">> => [#{<<"id">> => <<"pop-west">>, <<"region">> => <<"us-west">>, <<"endpoint">> => WestUrl, <<"priority">> => 90}]
             }]),
             _ = erpc:call(WestNode, workerd_rpc_federation, configure, [#{
                 <<"pop_id">> => <<"pop-west">>,
                 <<"region">> => <<"us-west">>,
                 <<"priority">> => 90,
                 <<"federation_token">> => FedToken,
                 <<"sync_interval_ms">> => 300,
                 <<"lease_ttl_ms">> => 900,
                 <<"peers">> => [#{<<"id">> => <<"pop-east">>, <<"region">> => <<"us-east">>, <<"endpoint">> => EastUrl, <<"priority">> => 100}]
             }]),

             %% 1. Global Leader Election: pop-east (priority 100) wins over pop-west (priority 90)
             ok = wait_until(fun() ->
                 SE = erpc:call(EastNode, workerd_rpc_federation, status, []),
                 SW = erpc:call(WestNode, workerd_rpc_federation, status, []),
                 maps:get(<<"is_global_leader">>, SE) =:= true andalso
                 maps:get(<<"global_leader_pop">>, SW) =:= <<"pop-east">> andalso
                 maps:get(<<"is_global_leader">>, SW) =:= false
             end, 5000),

             %% 2. Shared Worker Version Replication (East -> West, then West -> East)
             {ok, _} = erpc:call(EastNode, workerd_rpc_federation, version_publish, [#{
                 <<"script_name">> => <<"global-app">>,
                 <<"namespace">> => <<"default">>,
                 <<"version_id">> => <<"ver-1-east">>,
                 <<"main_module">> => <<"index.js">>,
                 <<"modules">> => [#{<<"name">> => <<"index.js">>, <<"type">> => <<"esm">>, <<"content_b64">> => base64:encode(<<"export default {}">>)}]
             }]),
             ok = wait_until(fun() ->
                 case erpc:call(WestNode, workerd_rpc_federation, version_get, [<<"default">>, <<"global-app">>]) of
                     {ok, V} -> maps:get(<<"version_id">>, V) =:= <<"ver-1-east">>;
                     _ -> false
                 end
             end, 3000),

             timer:sleep(10),
             {ok, _} = erpc:call(WestNode, workerd_rpc_federation, version_publish, [#{
                 <<"script_name">> => <<"global-app">>,
                 <<"namespace">> => <<"default">>,
                 <<"version_id">> => <<"ver-2-west">>,
                 <<"main_module">> => <<"index.js">>
             }]),
             ok = wait_until(fun() ->
                 case erpc:call(EastNode, workerd_rpc_federation, version_get, [<<"default">>, <<"global-app">>]) of
                     {ok, V} -> maps:get(<<"version_id">>, V) =:= <<"ver-2-west">>;
                     _ -> false
                 end
             end, 3000),

             %% 3. Eventually-Consistent KV + Tombstone Delete Propagation
             ok = erpc:call(EastNode, workerd_rpc_registry, kv_put, [<<"global-kv">>, <<"greeting">>, <<"hello-world">>]),
             ok = wait_until(fun() ->
                 erpc:call(WestNode, workerd_rpc_registry, kv_get, [<<"global-kv">>, <<"greeting">>]) =:= {ok, <<"hello-world">>}
             end, 3000),

             ok = erpc:call(WestNode, workerd_rpc_registry, kv_delete, [<<"global-kv">>, <<"greeting">>]),
             ok = wait_until(fun() ->
                 erpc:call(EastNode, workerd_rpc_registry, kv_get, [<<"global-kv">>, <<"greeting">>]) =:= {error, not_found}
             end, 3000),
             EastKvStats = erpc:call(EastNode, workerd_rpc_registry, kv_stats, []),
             ?assert(maps:get(<<"tombstones">>, EastKvStats) >= 1),

             %% 4. Simulated Partition -> Conflicting Concurrent Writes + Delete -> Anti-Entropy Partition Heal!
             ok = erpc:call(EastNode, workerd_rpc_registry, kv_put, [<<"part-kv">>, <<"to-delete">>, <<"alive">>]),
             ok = wait_until(fun() ->
                 erpc:call(WestNode, workerd_rpc_registry, kv_get, [<<"part-kv">>, <<"to-delete">>]) =:= {ok, <<"alive">>}
             end, 3000),

             %% Partition: disconnect peers on both POPs
             _ = erpc:call(EastNode, workerd_rpc_federation, remove_peer, [<<"pop-west">>]),
             _ = erpc:call(WestNode, workerd_rpc_federation, remove_peer, [<<"pop-east">>]),

             %% Conflicting writes while partitioned: East writes earlier, West writes 20ms later (higher HLC wins!)
             ok = erpc:call(EastNode, workerd_rpc_registry, kv_put, [<<"part-kv">>, <<"conflict">>, <<"east-earlier">>]),
             ok = erpc:call(EastNode, workerd_rpc_registry, kv_delete, [<<"part-kv">>, <<"to-delete">>]),
             timer:sleep(25),
             ok = erpc:call(WestNode, workerd_rpc_registry, kv_put, [<<"part-kv">>, <<"conflict">>, <<"west-later-wins">>]),
             ok = erpc:call(WestNode, workerd_rpc_registry, kv_put, [<<"part-kv">>, <<"west-only">>, <<"yes">>]),

             %% Verify diverged while partitioned
             ?assertEqual({ok, <<"east-earlier">>}, erpc:call(EastNode, workerd_rpc_registry, kv_get, [<<"part-kv">>, <<"conflict">>])),
             ?assertEqual({ok, <<"west-later-wins">>}, erpc:call(WestNode, workerd_rpc_registry, kv_get, [<<"part-kv">>, <<"conflict">>])),

             %% Heal partition + trigger anti-entropy sync
             _ = erpc:call(EastNode, workerd_rpc_federation, add_peer, [#{<<"id">> => <<"pop-west">>, <<"region">> => <<"us-west">>, <<"endpoint">> => WestUrl, <<"priority">> => 90}]),
             _ = erpc:call(WestNode, workerd_rpc_federation, add_peer, [#{<<"id">> => <<"pop-east">>, <<"region">> => <<"us-east">>, <<"endpoint">> => EastUrl, <<"priority">> => 100}]),
             _ = erpc:call(EastNode, workerd_rpc_federation, sync_now, []),

             %% Both POPs deterministically converge!
             ok = wait_until(fun() ->
                 erpc:call(EastNode, workerd_rpc_registry, kv_get, [<<"part-kv">>, <<"conflict">>]) =:= {ok, <<"west-later-wins">>} andalso
                 erpc:call(WestNode, workerd_rpc_registry, kv_get, [<<"part-kv">>, <<"conflict">>]) =:= {ok, <<"west-later-wins">>} andalso
                 erpc:call(EastNode, workerd_rpc_registry, kv_get, [<<"part-kv">>, <<"west-only">>]) =:= {ok, <<"yes">>} andalso
                 erpc:call(WestNode, workerd_rpc_registry, kv_get, [<<"part-kv">>, <<"to-delete">>]) =:= {error, not_found}
             end, 3000),

             %% 5. Manual Global Leader Step-Down Failover (leader.step_down on POP-East -> POP-West takes over!)
             _ = erpc:call(EastNode, workerd_rpc_leader, step_down, []),
             ok = wait_until(fun() ->
                 SW1 = erpc:call(WestNode, workerd_rpc_federation, status, []),
                 maps:get(<<"is_global_leader">>, SW1) =:= true andalso
                 maps:get(<<"global_leader_pop">>, SW1) =:= <<"pop-west">>
             end, 5000),

             %% 6. Hard-Crash Failover: Stop POP-East BEAM node -> POP-West stays healthy Global Leader!
             ok = peer:stop(EastPid),
             ok = wait_until(fun() ->
                 SW2 = erpc:call(WestNode, workerd_rpc_federation, status, []),
                 maps:get(<<"is_global_leader">>, SW2) =:= true andalso
                 maps:get(<<"global_leader_pop">>, SW2) =:= <<"pop-west">>
             end, 5000)
         after
             try peer:stop(EastPid) catch _:_ -> ok end,
             try peer:stop(WestPid) catch _:_ -> ok end
         end
     end}.

%%%===================================================================
%%% 3. Real 3-POP Global Leader Crash Failover (Regression Test for #63)
%%%    Verifies parallel election fan-out + same-term self-vote yielding +
%%%    split-vote jitter prevent livelock when POP-1 (highest priority) dies.
%%%===================================================================

three_pop_global_leader_failover_test_() ->
    {timeout, 45,
     fun() ->
         ?assertNotEqual(nonode@nohost, node()),
         EbinDir = filename:absname(filename:dirname(code:which(workerd_rpc_app))),
         CookieStr = atom_to_list(erlang:get_cookie()),
         FedToken = <<"fed-3pop-secret">>,

         IadName = list_to_atom("pop_iad_" ++ integer_to_list(erlang:unique_integer([positive]))),
         LhrName = list_to_atom("pop_lhr_" ++ integer_to_list(erlang:unique_integer([positive]))),
         NrtName = list_to_atom("pop_nrt_" ++ integer_to_list(erlang:unique_integer([positive]))),

         {ok, IadPid, IadNode} = peer:start_link(#{name => IadName, args => ["-setcookie", CookieStr, "-connect_all", "false", "-pa", EbinDir]}),
         {ok, LhrPid, LhrNode} = peer:start_link(#{name => LhrName, args => ["-setcookie", CookieStr, "-connect_all", "false", "-pa", EbinDir]}),
         {ok, NrtPid, NrtNode} = peer:start_link(#{name => NrtName, args => ["-setcookie", CookieStr, "-connect_all", "false", "-pa", EbinDir]}),
         try
             IadPort = start_pop_node(IadNode, <<"pop-iad">>, <<"us-east">>, 100, FedToken),
             LhrPort = start_pop_node(LhrNode, <<"pop-lhr">>, <<"eu-west">>, 90, FedToken),
             NrtPort = start_pop_node(NrtNode, <<"pop-nrt">>, <<"ap-northeast">>, 80, FedToken),

             IadUrl = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [IadPort])),
             LhrUrl = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [LhrPort])),
             NrtUrl = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [NrtPort])),

             PIad = #{<<"id">> => <<"pop-iad">>, <<"region">> => <<"us-east">>, <<"endpoint">> => IadUrl, <<"priority">> => 100},
             PLhr = #{<<"id">> => <<"pop-lhr">>, <<"region">> => <<"eu-west">>, <<"endpoint">> => LhrUrl, <<"priority">> => 90},
             PNrt = #{<<"id">> => <<"pop-nrt">>, <<"region">> => <<"ap-northeast">>, <<"endpoint">> => NrtUrl, <<"priority">> => 80},

             CfgBase = #{<<"federation_token">> => FedToken, <<"sync_interval_ms">> => 300, <<"lease_ttl_ms">> => 900},
             _ = erpc:call(IadNode, workerd_rpc_federation, configure, [CfgBase#{<<"pop_id">> => <<"pop-iad">>, <<"region">> => <<"us-east">>, <<"priority">> => 100, <<"peers">> => [PLhr, PNrt]}]),
             _ = erpc:call(LhrNode, workerd_rpc_federation, configure, [CfgBase#{<<"pop_id">> => <<"pop-lhr">>, <<"region">> => <<"eu-west">>, <<"priority">> => 90, <<"peers">> => [PIad, PNrt]}]),
             _ = erpc:call(NrtNode, workerd_rpc_federation, configure, [CfgBase#{<<"pop_id">> => <<"pop-nrt">>, <<"region">> => <<"ap-northeast">>, <<"priority">> => 80, <<"peers">> => [PIad, PLhr]}]),

             %% Initially pop-iad (prio 100) wins across all 3 POPs
             ok = wait_until(fun() ->
                 SI = erpc:call(IadNode, workerd_rpc_federation, status, []),
                 SL = erpc:call(LhrNode, workerd_rpc_federation, status, []),
                 SN = erpc:call(NrtNode, workerd_rpc_federation, status, []),
                 maps:get(<<"is_global_leader">>, SI) =:= true andalso
                 maps:get(<<"global_leader_pop">>, SL) =:= <<"pop-iad">> andalso
                 maps:get(<<"global_leader_pop">>, SN) =:= <<"pop-iad">>
             end, 5000),

             %% Hard-stop pop-iad -> pop-lhr (prio 90) MUST win quorum (2/3) with pop-nrt (prio 80) agreeing!
             ok = peer:stop(IadPid),
             ok = wait_until(fun() ->
                 SL = erpc:call(LhrNode, workerd_rpc_federation, status, []),
                 SN = erpc:call(NrtNode, workerd_rpc_federation, status, []),
                 maps:get(<<"is_global_leader">>, SL) =:= true andalso
                 maps:get(<<"global_leader_pop">>, SL) =:= <<"pop-lhr">> andalso
                 maps:get(<<"global_leader_pop">>, SN) =:= <<"pop-lhr">> andalso
                 maps:get(<<"is_global_leader">>, SN) =:= false
             end, 6000)
         after
             try peer:stop(IadPid) catch _:_ -> ok end,
             try peer:stop(LhrPid) catch _:_ -> ok end,
             try peer:stop(NrtPid) catch _:_ -> ok end
         end
     end}.

%%%===================================================================
%%% 4. Phase 5: 2-POP East/West Multi-Region Lag Matrix (HTTP + TCP RPC)
%%%    Verifies:
%%%    - POP_ROLE, POP_NAME, POP_COAST, ANYCAST_IPS, ANYCAST_DOMAIN, SIMULATED_WAN_RTT_MS
%%%    - GET /rpc/v1/pop/lag, GET /rpc/v1/pop/status & TCP JSON-RPC pop.lag_matrix
%%%    - Live RTT (>= SIMULATED_WAN_RTT_MS), HLC clock drift, KV CRDT lag & pending keys
%%%    - Worker version parity & lag growth during peer outage
%%%===================================================================

east_west_lag_matrix_test_() ->
    {timeout, 45,
     fun() ->
         ?assertNotEqual(nonode@nohost, node()),
         EbinDir = filename:absname(filename:dirname(code:which(workerd_rpc_app))),
         CookieStr = atom_to_list(erlang:get_cookie()),
         FedToken = <<"fed-lag-p5">>,

         EastName = list_to_atom("lag_east_" ++ integer_to_list(erlang:unique_integer([positive]))),
         WestName = list_to_atom("lag_west_" ++ integer_to_list(erlang:unique_integer([positive]))),
         {ok, EastPid, EastNode} = peer:start_link(#{
             name => EastName,
             args => ["-setcookie", CookieStr, "-connect_all", "false", "-pa", EbinDir]
         }),
         {ok, WestPid, WestNode} = peer:start_link(#{
             name => WestName,
             args => ["-setcookie", CookieStr, "-connect_all", "false", "-pa", EbinDir]
         }),
         try
             EastHttpPort = start_pop_node(EastNode, <<"pop-us-east">>, <<"us-east-1">>, 100, FedToken),
             WestHttpPort = start_pop_node(WestNode, <<"pop-us-west">>, <<"us-west-2">>, 90, FedToken),
             EastTcpPort = erpc:call(EastNode, workerd_rpc_tcp, port, []),
             EastUrl = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [EastHttpPort])),
             WestUrl = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [WestHttpPort])),

             AnycastIps = [<<"198.51.100.10">>, <<"203.0.113.10">>],
             SingleDomain = <<"edge.workerd.local">>,

             _ = erpc:call(EastNode, workerd_rpc_federation, configure, [#{
                 <<"pop_id">> => <<"pop-us-east">>,
                 <<"pop_name">> => <<"US East (Virginia)">>,
                 <<"region">> => <<"us-east-1">>,
                 <<"coast">> => <<"east">>,
                 <<"role">> => <<"primary_ingress">>,
                 <<"priority">> => 100,
                 <<"anycast_ips">> => AnycastIps,
                 <<"single_domain">> => SingleDomain,
                 <<"simulated_wan_rtt_ms">> => 35,
                 <<"federation_token">> => FedToken,
                 <<"sync_interval_ms">> => 400,
                 <<"lease_ttl_ms">> => 1200,
                 <<"peers">> => [#{<<"id">> => <<"pop-us-west">>, <<"region">> => <<"us-west-2">>, <<"endpoint">> => WestUrl, <<"priority">> => 90}]
             }]),
             _ = erpc:call(WestNode, workerd_rpc_federation, configure, [#{
                 <<"pop_id">> => <<"pop-us-west">>,
                 <<"pop_name">> => <<"US West (Oregon)">>,
                 <<"region">> => <<"us-west-2">>,
                 <<"coast">> => <<"west">>,
                 <<"role">> => <<"edge">>,
                 <<"priority">> => 90,
                 <<"anycast_ips">> => AnycastIps,
                 <<"single_domain">> => SingleDomain,
                 <<"simulated_wan_rtt_ms">> => 35,
                 <<"federation_token">> => FedToken,
                 <<"sync_interval_ms">> => 400,
                 <<"lease_ttl_ms">> => 1200,
                 <<"peers">> => [#{<<"id">> => <<"pop-us-east">>, <<"region">> => <<"us-east-1">>, <<"endpoint">> => EastUrl, <<"priority">> => 100}]
             }]),

             %% Register a worker route, a KV key, a custom domain, a custom route, and a WorkerVersion on pop-us-east
             {ok, _} = erpc:call(EastNode, workerd_rpc_registry, route_upsert, [#{
                 <<"worker">> => <<"showcase">>,
                 <<"namespace">> => <<"default">>,
                 <<"service_url">> => <<"http://workerd-east:8080">>,
                 <<"ready">> => true
             }]),
             {ok, _} = erpc:call(EastNode, workerd_rpc_registry, domain_upsert, [#{
                 <<"hostname">> => <<"showcase.acme.test">>,
                 <<"worker">> => <<"showcase">>,
                 <<"zone_name">> => <<"acme.test">>,
                 <<"tls_secret">> => <<"showcase-tls">>
             }]),
             {ok, _} = erpc:call(EastNode, workerd_rpc_registry, route_pattern_upsert, [#{
                 <<"pattern">> => <<"*.acme.test/api/*">>,
                 <<"worker">> => <<"showcase">>,
                 <<"priority">> => 50
             }]),
             ok = erpc:call(EastNode, workerd_rpc_registry, kv_put, [<<"edge-kv">>, <<"region-key">>, <<"east-val">>]),
             {ok, _} = erpc:call(EastNode, workerd_rpc_federation, version_publish, [#{
                 <<"script_name">> => <<"showcase">>,
                 <<"namespace">> => <<"default">>,
                 <<"version_id">> => <<"v1-east">>
             }]),

             %% Wait for Global Leader election & full sync convergence
             ok = wait_until(fun() ->
                 SE = erpc:call(EastNode, workerd_rpc_federation, status, []),
                 SW = erpc:call(WestNode, workerd_rpc_federation, status, []),
                 maps:get(<<"is_global_leader">>, SE) =:= true andalso
                 maps:get(<<"global_leader_pop">>, SW) =:= <<"pop-us-east">>
             end, 5000),
             _ = erpc:call(EastNode, workerd_rpc_federation, sync_now, []),
             _ = erpc:call(WestNode, workerd_rpc_federation, sync_now, []),

             %% Verify Custom Domain & Custom Route replicated from pop-us-east to pop-us-west
             WestDomMatch = erpc:call(WestNode, workerd_rpc_registry, route_match, [<<"showcase.acme.test">>, <<"/hello">>]),
             ?assertEqual(true, maps:get(<<"matched">>, WestDomMatch)),
             ?assertEqual(<<"custom_domain">>, maps:get(<<"match_type">>, WestDomMatch)),
             ?assertEqual(<<"showcase">>, maps:get(<<"worker">>, WestDomMatch)),
             WestRouteMatch = erpc:call(WestNode, workerd_rpc_registry, route_match, [<<"sub.acme.test">>, <<"/api/v1">>]),
             ?assertEqual(true, maps:get(<<"matched">>, WestRouteMatch)),
             ?assertEqual(<<"custom_route">>, maps:get(<<"match_type">>, WestRouteMatch)),
             ?assertEqual(<<"showcase">>, maps:get(<<"worker">>, WestRouteMatch)),

             %% 1. Verify HTTP GET /rpc/v1/pop/lag on pop-us-east
             {ok, {{_, 200, _}, _, EastLagBin}} = httpc:request(
                 get,
                 {binary_to_list(<<EastUrl/binary, "/rpc/v1/pop/lag">>), []},
                 [{timeout, 3000}],
                 [{body_format, binary}]
             ),
             {ok, EastLag} = workerd_rpc_config:json_decode(EastLagBin),
             ?assertEqual(true, maps:get(<<"ok">>, EastLag)),
             ?assertEqual(<<"pop-us-east">>, maps:get(<<"pop_id">>, EastLag)),
             ?assertEqual(<<"US East (Virginia)">>, maps:get(<<"pop_name">>, EastLag)),
             ?assertEqual(<<"us-east-1">>, maps:get(<<"region">>, EastLag)),
             ?assertEqual(<<"east">>, maps:get(<<"coast">>, EastLag)),
             ?assertEqual(<<"primary_ingress">>, maps:get(<<"role">>, EastLag)),
             ?assertEqual(AnycastIps, maps:get(<<"anycast_ips">>, EastLag)),
             ?assertEqual(SingleDomain, maps:get(<<"single_domain">>, EastLag)),
             ?assertEqual(true, maps:get(<<"is_global_leader">>, EastLag)),
             ?assertEqual(<<"pop-us-east">>, maps:get(<<"global_leader_pop">>, EastLag)),
             ?assert(maps:get(<<"global_term">>, EastLag) >= 1),
             ?assert(maps:get(<<"measured_at_ms">>, EastLag) > 0),
             ?assert(maps:get(<<"kv_keys">>, EastLag) >= 1),
             ?assert(maps:get(<<"replicated_versions">>, EastLag) >= 1),
             ?assert(maps:get(<<"active_workers">>, EastLag) >= 1),
             ?assert(is_map(maps:get(<<"storage_backends">>, EastLag))),

             [WestPeer] = maps:get(<<"peers">>, EastLag),
             ?assertEqual(<<"pop-us-west">>, maps:get(<<"pop_id">>, WestPeer)),
             ?assertEqual(<<"us-west-2">>, maps:get(<<"region">>, WestPeer)),
             ?assertEqual(WestUrl, maps:get(<<"url">>, WestPeer)),
             ?assertEqual(<<"healthy">>, maps:get(<<"status">>, WestPeer)),
             ?assert(maps:get(<<"rtt_ms">>, WestPeer) >= 35),
             ?assert(abs(maps:get(<<"hlc_drift_ms">>, WestPeer)) < 2000),
             ?assertEqual(0, maps:get(<<"kv_pending_keys">>, WestPeer)),
             ?assertEqual(0, maps:get(<<"kv_lag_ms">>, WestPeer)),
             ?assertEqual(true, maps:get(<<"version_parity">>, WestPeer)),
             ?assertEqual(0, maps:get(<<"missing_versions">>, WestPeer)),
             ?assertEqual(0, maps:get(<<"version_lag_ms">>, WestPeer)),
             ?assert(maps:get(<<"last_sync_ms">>, WestPeer) > 0),

             %% 2. Verify HTTP GET /rpc/v1/pop/status embeds role, pop_name, coast, anycast_ips, single_domain & peer lag fields
             {ok, {{_, 200, _}, _, EastStatusBin}} = httpc:request(
                 get,
                 {binary_to_list(<<EastUrl/binary, "/rpc/v1/pop/status">>), []},
                 [{timeout, 3000}],
                 [{body_format, binary}]
             ),
             {ok, EastStatus} = workerd_rpc_config:json_decode(EastStatusBin),
             ?assertEqual(<<"primary_ingress">>, maps:get(<<"role">>, EastStatus)),
             ?assertEqual(<<"US East (Virginia)">>, maps:get(<<"pop_name">>, EastStatus)),
             ?assertEqual(<<"east">>, maps:get(<<"coast">>, EastStatus)),
             ?assertEqual(AnycastIps, maps:get(<<"anycast_ips">>, EastStatus)),
             ?assertEqual(SingleDomain, maps:get(<<"single_domain">>, EastStatus)),
             [StatusWestPeer] = maps:get(<<"peers">>, EastStatus),
             ?assert(maps:get(<<"rtt_ms">>, StatusWestPeer) >= 35),
             ?assertEqual(0, maps:get(<<"kv_lag_ms">>, StatusWestPeer)),
             ?assertEqual(0, maps:get(<<"version_lag_ms">>, StatusWestPeer)),
             ?assertEqual(true, maps:get(<<"version_parity">>, StatusWestPeer)),

             %% 3. Verify TCP JSON-RPC pop.lag_matrix on pop-us-east
             TcpResp = tcp_rpc_call(EastTcpPort, <<"pop.lag_matrix">>, #{}),
             ?assertEqual(true, maps:get(<<"ok">>, TcpResp)),
             TcpLag = maps:get(<<"result">>, TcpResp),
             ?assertEqual(<<"pop-us-east">>, maps:get(<<"pop_id">>, TcpLag)),
             ?assertEqual(<<"US East (Virginia)">>, maps:get(<<"pop_name">>, TcpLag)),
             ?assertEqual(<<"primary_ingress">>, maps:get(<<"role">>, TcpLag)),
             ?assertEqual(SingleDomain, maps:get(<<"single_domain">>, TcpLag)),
             ?assertEqual(1, length(maps:get(<<"peers">>, TcpLag))),

             %% 4. Verify pop-us-west also reports converged lag & RTT toward pop-us-east
             WestLag = erpc:call(WestNode, workerd_rpc_federation, lag_matrix, []),
             ?assertEqual(<<"edge">>, maps:get(<<"role">>, WestLag)),
             ?assertEqual(<<"west">>, maps:get(<<"coast">>, WestLag)),
             [EastPeerOnWest] = maps:get(<<"peers">>, WestLag),
             ?assertEqual(<<"pop-us-east">>, maps:get(<<"pop_id">>, EastPeerOnWest)),
             ?assertEqual(<<"healthy">>, maps:get(<<"status">>, EastPeerOnWest)),
             ?assert(maps:get(<<"rtt_ms">>, EastPeerOnWest) >= 35),
             ?assertEqual(true, maps:get(<<"version_parity">>, EastPeerOnWest)),

             %% 5. Simulate peer outage: stop pop-us-west, write new KV key + publish new version on pop-us-east
             %%    -> kv_pending_keys, kv_lag_ms, missing_versions, version_lag_ms, version_parity MUST reflect divergence!
             ok = peer:stop(WestPid),
             ok = erpc:call(EastNode, workerd_rpc_registry, kv_put, [<<"edge-kv">>, <<"post-outage-key">>, <<"pending-val">>]),
             {ok, _} = erpc:call(EastNode, workerd_rpc_federation, version_publish, [#{
                 <<"script_name">> => <<"new-worker">>,
                 <<"namespace">> => <<"default">>,
                 <<"version_id">> => <<"v2-east-only">>
             }]),
             timer:sleep(30),
             _ = erpc:call(EastNode, workerd_rpc_federation, sync_now, []),

             LagAfterOutage = erpc:call(EastNode, workerd_rpc_federation, lag_matrix, []),
             [DownWestPeer] = maps:get(<<"peers">>, LagAfterOutage),
             ?assertEqual(<<"unreachable">>, maps:get(<<"status">>, DownWestPeer)),
             ?assert(maps:get(<<"kv_pending_keys">>, DownWestPeer) >= 1),
             ?assert(maps:get(<<"kv_lag_ms">>, DownWestPeer) >= 1),
             ?assert(maps:get(<<"missing_versions">>, DownWestPeer) >= 1),
             ?assertEqual(false, maps:get(<<"version_parity">>, DownWestPeer)),
             ?assert(maps:get(<<"version_lag_ms">>, DownWestPeer) >= 1)
         after
             try peer:stop(EastPid) catch _:_ -> ok end,
             try peer:stop(WestPid) catch _:_ -> ok end
         end
     end}.

tcp_rpc_call(Port, Method, Params) ->
    {ok, Sock} = gen_tcp:connect("127.0.0.1", Port, [binary, {packet, 4}, {active, false}], 3000),
    try
        Req = workerd_rpc_config:json_encode(#{
            <<"id">> => <<"lag-test-1">>,
            <<"method">> => Method,
            <<"params">> => Params
        }),
        ok = gen_tcp:send(Sock, Req),
        {ok, RespBin} = gen_tcp:recv(Sock, 0, 5000),
        {ok, Decoded} = workerd_rpc_config:json_decode(RespBin),
        Decoded
    after
        gen_tcp:close(Sock)
    end.

start_pop_node(Node, PopId, Region, Priority, FedToken) ->
    _ = erpc:call(Node, application, load, [workerd_rpc]),
    ok = erpc:call(Node, application, set_env, [workerd_rpc, tcp_port, 0]),
    ok = erpc:call(Node, application, set_env, [workerd_rpc, http_port, 0]),
    ok = erpc:call(Node, application, set_env, [workerd_rpc, auth_token, <<>>]),
    ok = erpc:call(Node, application, set_env, [workerd_rpc, pop_id, PopId]),
    ok = erpc:call(Node, application, set_env, [workerd_rpc, pop_region, Region]),
    ok = erpc:call(Node, application, set_env, [workerd_rpc, pop_priority, Priority]),
    ok = erpc:call(Node, application, set_env, [workerd_rpc, federation_token, FedToken]),
    ok = erpc:call(Node, application, set_env, [workerd_rpc, federation_sync_interval_ms, 300]),
    ok = erpc:call(Node, application, set_env, [workerd_rpc, federation_lease_ttl_ms, 900]),
    ok = erpc:call(Node, application, set_env, [workerd_rpc, federation_peers, []]),
    {ok, _} = erpc:call(Node, application, ensure_all_started, [workerd_rpc]),
    erpc:call(Node, workerd_rpc_http, port, []).

wait_until(Fun, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    wait_until_loop(Fun, Deadline).

wait_until_loop(Fun, Deadline) ->
    case Fun() of
        true -> ok;
        false ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true -> error(wait_until_timeout);
                false -> timer:sleep(40), wait_until_loop(Fun, Deadline)
            end
    end.
