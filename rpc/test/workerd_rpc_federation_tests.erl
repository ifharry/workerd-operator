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
