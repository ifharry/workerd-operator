-module(workerd_rpc_cluster_tests).
-include_lib("eunit/include/eunit.hrl").

cluster_replication_test_() ->
    {timeout, 30,
     {setup,
      fun() ->
          ?assertNotEqual(nonode@nohost, node()),
          %% Start workerd_rpc on local node (Node 1)
          _ = application:load(workerd_rpc),
          application:set_env(workerd_rpc, tcp_port, 0),
          application:set_env(workerd_rpc, http_port, 0),
          application:set_env(workerd_rpc, auth_token, <<>>),
          {ok, _} = application:ensure_all_started(workerd_rpc),

          %% Spawn a real 2nd distributed Erlang node via OTP `peer`
          EbinDir = filename:absname(filename:dirname(code:which(workerd_rpc_app))),
          CookieStr = atom_to_list(erlang:get_cookie()),
          PeerName = list_to_atom("workerd_rpc_peer_" ++ integer_to_list(erlang:unique_integer([positive]))),
          {ok, PeerPid, PeerNode} = peer:start_link(#{
              name => PeerName,
              args => ["-setcookie", CookieStr, "-pa", EbinDir]
          }),
          _ = erpc:call(PeerNode, application, load, [workerd_rpc]),
          ok = erpc:call(PeerNode, application, set_env, [workerd_rpc, tcp_port, 0]),
          ok = erpc:call(PeerNode, application, set_env, [workerd_rpc, http_port, 0]),
          ok = erpc:call(PeerNode, application, set_env, [workerd_rpc, auth_token, <<>>]),
          {ok, _} = erpc:call(PeerNode, application, ensure_all_started, [workerd_rpc]),

          %% Wait briefly for pg cluster membership to converge across both nodes
          ok = wait_until(fun() ->
              length(pg:get_members(workerd_rpc_pg, {cluster, registry})) >= 2
          end, 3000),
          #{peer_pid => PeerPid, peer_node => PeerNode}
      end,
      fun(#{peer_pid := PeerPid}) ->
          try peer:stop(PeerPid) catch _:_ -> ok end,
          application:stop(workerd_rpc)
      end,
      fun(Ctx) ->
          [
              {"2-node cluster topology visibility", fun() -> cluster_topology_test(Ctx) end},
              {"2-node route & custom binding replication", fun() -> route_and_binding_replication_test(Ctx) end},
              {"2-node KV replication", fun() -> kv_replication_test(Ctx) end},
              {"2-node distributed pg tail fan-out & history sync", fun() -> distributed_tail_fanout_test(Ctx) end}
          ]
      end}}.

cluster_topology_test(#{peer_node := PeerNode}) ->
    Nodes = workerd_rpc_registry:cluster_nodes(),
    ?assert(lists:member(node(), Nodes)),
    ?assert(lists:member(PeerNode, Nodes)),
    Status = workerd_rpc_dispatch:cluster_status(),
    ?assert(lists:member(atom_to_binary(PeerNode, utf8), maps:get(<<"connected_peers">>, Status))).

route_and_binding_replication_test(#{peer_node := PeerNode}) ->
    %% Upsert route on Node 1 -> verify visible on Node 2
    {ok, _} = workerd_rpc_registry:route_upsert(#{
        <<"worker">> => <<"edge-api">>,
        <<"namespace">> => <<"prod">>,
        <<"service_url">> => <<"http://worker-edge-api.prod.svc:8080">>,
        <<"version_id">> => <<"v-cluster-1">>,
        <<"ready">> => true
    }),
    ok = wait_until(fun() ->
        case erpc:call(PeerNode, workerd_rpc_registry, route_resolve, [<<"edge-api">>]) of
            {ok, R} -> maps:get(<<"version_id">>, R) =:= <<"v-cluster-1">>;
            _ -> false
        end
    end, 3000),

    %% Delete route on Node 2 -> verify removed on Node 1
    ok = erpc:call(PeerNode, workerd_rpc_registry, route_delete, [<<"prod">>, <<"edge-api">>]),
    ok = wait_until(fun() ->
        workerd_rpc_registry:route_resolve(<<"edge-api">>) =:= {error, not_found}
    end, 3000),

    %% Register custom binding on Node 1 -> invoke on Node 2!
    {ok, _} = workerd_rpc_registry:binding_register(#{
        <<"binding_type">> => <<"cluster_echo">>,
        <<"namespace">> => <<"default">>,
        <<"provider">> => #{<<"kind">> => <<"echo">>, <<"default_config">> => #{<<"replicated">> => true}},
        <<"methods">> => [<<"echo">>]
    }),
    ok = wait_until(fun() ->
        case erpc:call(PeerNode, workerd_rpc_registry, binding_resolve, [<<"default">>, <<"cluster_echo">>]) of
            {ok, _} -> true;
            _ -> false
        end
    end, 3000),
    {ok, PeerInvokeRes} = erpc:call(PeerNode, workerd_rpc_bindings, invoke, [#{
        <<"worker">> => <<"remote-w">>,
        <<"binding_type">> => <<"cluster_echo">>,
        <<"method">> => <<"echo">>,
        <<"args">> => [<<"from-node-2">>]
    }]),
    ?assertEqual([<<"from-node-2">>], maps:get(<<"args">>, PeerInvokeRes)),
    ?assertEqual(#{<<"replicated">> => true}, maps:get(<<"config">>, PeerInvokeRes)).

kv_replication_test(#{peer_node := PeerNode}) ->
    ok = workerd_rpc_registry:kv_put(<<"cluster-kv">>, <<"shared-key">>, <<"replicated-val">>),
    ok = wait_until(fun() ->
        erpc:call(PeerNode, workerd_rpc_registry, kv_get, [<<"cluster-kv">>, <<"shared-key">>]) =:= {ok, <<"replicated-val">>}
    end, 3000),

    %% Also test explicit anti-entropy sync_peers/0
    {ok, PeerCount} = workerd_rpc_registry:sync_peers(),
    ?assert(PeerCount >= 1).

distributed_tail_fanout_test(#{peer_node := PeerNode}) ->
    %% Subscribe on Node 1, publish on Node 2 -> live pg delivery across nodes!
    ok = workerd_rpc_tail:subscribe(<<"dist-worker">>, self()),
    ok = wait_until(fun() ->
        erpc:call(PeerNode, workerd_rpc_tail, subscriber_count, [<<"dist-worker">>]) >= 1
    end, 3000),

    {ok, 1, Subs} = erpc:call(PeerNode, workerd_rpc_tail, publish, [
        <<"dist-worker">>,
        <<"default">>,
        [#{<<"outcome">> => <<"ok">>, <<"logs">> => [#{<<"message">> => [<<"cross-node-log">>]}]}]
    ]),
    ?assert(Subs >= 1),

    receive
        {tail_event, <<"dist-worker">>, Ev} ->
            ?assertEqual(<<"ok">>, maps:get(<<"outcome">>, Ev))
    after 3000 ->
        error(did_not_receive_cross_node_tail_event)
    end,

    %% Ring buffer history also replicated to Node 1
    ok = wait_until(fun() ->
        length(workerd_rpc_tail:history(<<"dist-worker">>, 10)) >= 1
    end, 3000),
    ok = workerd_rpc_tail:unsubscribe(<<"dist-worker">>, self()).

wait_until(Fun, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    wait_until_loop(Fun, Deadline).

wait_until_loop(Fun, Deadline) ->
    case Fun() of
        true ->
            ok;
        false ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true -> error(wait_until_timeout);
                false ->
                    timer:sleep(30),
                    wait_until_loop(Fun, Deadline)
            end
    end.
