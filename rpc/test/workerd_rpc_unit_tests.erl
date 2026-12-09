-module(workerd_rpc_unit_tests).
-include_lib("eunit/include/eunit.hrl").

%% Test-only custom provider callback for verifying timeout & crash fault isolation
-export([invoke/4]).

invoke(<<"sleep">>, [Ms], _Config, _Meta) ->
    timer:sleep(Ms),
    {ok, <<"awake">>};
invoke(<<"crash">>, _Args, _Config, _Meta) ->
    error(deliberate_provider_crash);
invoke(<<"ok">>, Args, _Config, _Meta) ->
    {ok, #{<<"custom_mod">> => true, <<"args">> => Args}}.

%%%===================================================================
%%% Pure Unit Tests (no app startup needed)
%%%===================================================================

config_json_and_auth_test() ->
    Bin = workerd_rpc_config:json_encode(#{<<"k">> => <<"v">>, <<"n">> => 42, <<"ok">> => true, <<"nil">> => undefined}),
    {ok, Decoded} = workerd_rpc_config:json_decode(Bin),
    ?assertEqual(<<"v">>, maps:get(<<"k">>, Decoded)),
    ?assertEqual(42, maps:get(<<"n">>, Decoded)),
    ?assertEqual(true, maps:get(<<"ok">>, Decoded)),
    ?assertEqual(null, maps:get(<<"nil">>, Decoded)),
    ?assertMatch({error, {invalid_json, _, _}}, workerd_rpc_config:json_decode(<<"{bad json">>)),

    application:set_env(workerd_rpc, auth_token, <<>>),
    ?assertEqual(ok, workerd_rpc_config:check_auth(undefined)),

    application:set_env(workerd_rpc, auth_token, <<"tok-123">>),
    ?assertEqual({error, unauthorized}, workerd_rpc_config:check_auth(undefined)),
    ?assertEqual({error, unauthorized}, workerd_rpc_config:check_auth(<<"wrong">>)),
    ?assertEqual({error, unauthorized}, workerd_rpc_config:check_auth(<<"tok-124">>)),
    ?assertEqual(ok, workerd_rpc_config:check_auth(<<"tok-123">>)),
    application:set_env(workerd_rpc, auth_token, <<>>).

pop_anycast_config_test() ->
    %% Defaults when unset
    _ = os:unsetenv("POP_ROLE"),
    _ = os:unsetenv("POP_NAME"),
    _ = os:unsetenv("POP_COAST"),
    _ = os:unsetenv("ANYCAST_IPS"),
    _ = os:unsetenv("ANYCAST_DOMAIN"),
    _ = os:unsetenv("SIMULATED_WAN_RTT_MS"),
    ?assertEqual(<<"edge">>, workerd_rpc_config:pop_role()),
    ?assertEqual(<<>>, workerd_rpc_config:pop_coast()),
    ?assertEqual([], workerd_rpc_config:anycast_ips()),
    ?assertEqual(<<>>, workerd_rpc_config:anycast_domain()),
    ?assertEqual(0, workerd_rpc_config:simulated_wan_rtt_ms()),

    %% Explicit env var overrides
    true = os:putenv("POP_ROLE", "primary_ingress"),
    true = os:putenv("POP_NAME", "US East (Virginia)"),
    true = os:putenv("POP_COAST", "east"),
    true = os:putenv("ANYCAST_IPS", "198.51.100.10, 203.0.113.10"),
    true = os:putenv("ANYCAST_DOMAIN", "edge.workerd.local"),
    true = os:putenv("SIMULATED_WAN_RTT_MS", "38"),
    try
        ?assertEqual(<<"primary_ingress">>, workerd_rpc_config:pop_role()),
        ?assertEqual(<<"US East (Virginia)">>, workerd_rpc_config:pop_name()),
        ?assertEqual(<<"east">>, workerd_rpc_config:pop_coast()),
        ?assertEqual([<<"198.51.100.10">>, <<"203.0.113.10">>], workerd_rpc_config:anycast_ips()),
        ?assertEqual(<<"edge.workerd.local">>, workerd_rpc_config:anycast_domain()),
        ?assertEqual(38, workerd_rpc_config:simulated_wan_rtt_ms())
    after
        _ = os:unsetenv("POP_ROLE"),
        _ = os:unsetenv("POP_NAME"),
        _ = os:unsetenv("POP_COAST"),
        _ = os:unsetenv("ANYCAST_IPS"),
        _ = os:unsetenv("ANYCAST_DOMAIN"),
        _ = os:unsetenv("SIMULATED_WAN_RTT_MS")
    end.

redis_resp_codec_and_uri_test() ->
    ?assertEqual(
        <<"*3\r\n$3\r\nSET\r\n$3\r\nfoo\r\n$3\r\nbar\r\n">>,
        workerd_rpc_provider_redis:encode_resp([<<"SET">>, <<"foo">>, <<"bar">>])
    ),
    {ok, P1} = workerd_rpc_provider_redis:parse_endpoint(<<"redis://127.0.0.1:6380/2">>),
    ?assertEqual(#{host => "127.0.0.1", port => 6380, password => <<>>, db => 2}, P1),
    {ok, P2} = workerd_rpc_provider_redis:parse_endpoint(<<"redis://:s3cr3t@redis.default.svc:6379">>),
    ?assertEqual(#{host => "redis.default.svc", port => 6379, password => <<"s3cr3t">>, db => undefined}, P2),
    {ok, P3} = workerd_rpc_provider_redis:parse_endpoint(<<"localhost:6399">>),
    ?assertEqual(#{host => "localhost", port => 6399, password => <<>>, db => undefined}, P3).

%%%===================================================================
%%% Stateful OTP Component Tests (with app running on ephemeral ports)
%%%===================================================================

stateful_unit_test_() ->
    {setup,
     fun() ->
         _ = application:load(workerd_rpc),
         application:set_env(workerd_rpc, tcp_port, 0),
         application:set_env(workerd_rpc, http_port, 0),
         application:set_env(workerd_rpc, auth_token, <<>>),
         application:set_env(workerd_rpc, tail_ring_size, 5),
         {ok, Started} = application:ensure_all_started(workerd_rpc),
         Started
     end,
     fun(_Started) ->
         application:stop(workerd_rpc),
         application:set_env(workerd_rpc, tail_ring_size, 200)
     end,
     [
         {"Registry routes & namespace fallback bindings", fun check_registry_routes_and_bindings/0},
         {"KV TTL expiry & cursor pagination", fun check_kv_ttl_and_pagination/0},
         {"Built-in echo/kv/pubsub/redis providers", fun check_builtin_providers/0},
         {"Fault-isolated provider timeout & crash recovery", fun check_provider_fault_isolation/0},
         {"Async peer discovery never blocks registry gen_server", fun check_async_peer_discovery_nonblocking/0},
         {"Tail ring buffer & pg pub/sub", fun check_tail_ring_buffer_and_pubsub/0}
     ]}.

check_registry_routes_and_bindings() ->
    {ok, _} = workerd_rpc_registry:route_upsert(#{
        <<"worker">> => <<"hello">>,
        <<"namespace">> => <<"default">>,
        <<"service_url">> => <<"http://worker-hello.default.svc:8080">>,
        <<"public_url">> => <<"http://localhost:8787/w/hello">>,
        <<"version_id">> => <<"v1">>,
        <<"ready">> => true
    }),
    {ok, Route} = workerd_rpc_registry:route_resolve(<<"hello">>),
    ?assertEqual(<<"http://worker-hello.default.svc:8080">>, maps:get(<<"service_url">>, Route)),
    ?assert(length(workerd_rpc_registry:route_list()) >= 1),

    ok = workerd_rpc_registry:route_delete(<<"default">>, <<"hello">>),
    ?assertEqual({error, not_found}, workerd_rpc_registry:route_resolve(<<"hello">>)),

    %% Built-in bindings resolve automatically
    {ok, BuiltinEcho} = workerd_rpc_registry:binding_resolve(<<"team-a">>, <<"custom_echo">>),
    ?assertEqual(true, maps:get(<<"builtin">>, BuiltinEcho)),

    %% Namespace-specific CustomBinding overrides workerd-system and builtin
    {ok, _} = workerd_rpc_registry:binding_register(#{
        <<"binding_type">> => <<"custom_echo">>,
        <<"namespace">> => <<"workerd-system">>,
        <<"provider">> => #{<<"kind">> => <<"echo">>, <<"default_config">> => #{<<"scope">> => <<"sys">>}},
        <<"description">> => <<"system override">>
    }),
    {ok, _} = workerd_rpc_registry:binding_register(#{
        <<"binding_type">> => <<"custom_echo">>,
        <<"namespace">> => <<"team-a">>,
        <<"provider">> => #{<<"kind">> => <<"echo">>, <<"default_config">> => #{<<"scope">> => <<"team-a">>}},
        <<"description">> => <<"team override">>
    }),
    {ok, ResTeam} = workerd_rpc_registry:binding_resolve(<<"team-a">>, <<"custom_echo">>),
    ?assertEqual(<<"team-a">>, maps:get(<<"namespace">>, ResTeam)),
    {ok, ResOther} = workerd_rpc_registry:binding_resolve(<<"team-b">>, <<"custom_echo">>),
    ?assertEqual(<<"workerd-system">>, maps:get(<<"namespace">>, ResOther)),

    ok = workerd_rpc_registry:binding_unregister(<<"team-a">>, <<"custom_echo">>),
    ok = workerd_rpc_registry:binding_unregister(<<"workerd-system">>, <<"custom_echo">>).

check_kv_ttl_and_pagination() ->
    Ns = <<"unit-kv-ns">>,
    ok = workerd_rpc_registry:kv_put(Ns, <<"app:1">>, <<"v1">>),
    ok = workerd_rpc_registry:kv_put(Ns, <<"app:2">>, <<"v2">>),
    ok = workerd_rpc_registry:kv_put(Ns, <<"app:3">>, <<"v3">>),
    ok = workerd_rpc_registry:kv_put(Ns, <<"other:1">>, <<"o1">>),

    ?assertEqual({ok, <<"v2">>}, workerd_rpc_registry:kv_get(Ns, <<"app:2">>)),

    %% Prefix + Limit + Cursor pagination
    Page1 = workerd_rpc_registry:kv_list(Ns, #{<<"prefix">> => <<"app:">>, <<"limit">> => 2}),
    ?assertEqual([<<"app:1">>, <<"app:2">>], maps:get(keys, Page1)),
    ?assertEqual(false, maps:get(list_complete, Page1)),
    Cursor = maps:get(cursor, Page1),
    Page2 = workerd_rpc_registry:kv_list(Ns, #{<<"prefix">> => <<"app:">>, <<"limit">> => 2, <<"cursor">> => Cursor}),
    ?assertEqual([<<"app:3">>], maps:get(keys, Page2)),
    ?assertEqual(true, maps:get(list_complete, Page2)),

    %% TTL expiration (1 second)
    ok = workerd_rpc_registry:kv_put(Ns, <<"ephemeral">>, <<"temp">>, #{<<"ttl">> => 1}),
    ?assertEqual({ok, <<"temp">>}, workerd_rpc_registry:kv_get(Ns, <<"ephemeral">>)),
    timer:sleep(1100),
    ?assertEqual({error, not_found}, workerd_rpc_registry:kv_get(Ns, <<"ephemeral">>)).

check_builtin_providers() ->
    %% 1. Echo
    {ok, PingRes} = workerd_rpc_bindings:invoke(#{
        <<"worker">> => <<"w1">>,
        <<"binding_type">> => <<"custom_echo">>,
        <<"binding_name">> => <<"ECHO">>,
        <<"method">> => <<"ping">>,
        <<"args">> => []
    }),
    ?assertEqual(true, maps:get(<<"pong">>, PingRes)),

    {ok, EchoRes} = workerd_rpc_bindings:invoke(#{
        <<"worker">> => <<"w1">>,
        <<"binding_type">> => <<"custom_echo">>,
        <<"binding_name">> => <<"ECHO">>,
        <<"config">> => #{<<"label">> => <<"demo">>},
        <<"method">> => <<"echo">>,
        <<"args">> => [<<"hello">>, 123]
    }),
    ?assertEqual([<<"hello">>, 123], maps:get(<<"args">>, EchoRes)),
    ?assertEqual(#{<<"label">> => <<"demo">>}, maps:get(<<"config">>, EchoRes)),

    ?assertEqual({ok, 42}, workerd_rpc_bindings:invoke(#{
        <<"binding_type">> => <<"custom_echo">>,
        <<"method">> => <<"add">>,
        <<"args">> => [40, 2]
    })),

    %% 2. KV provider
    KvBase = #{<<"worker">> => <<"w1">>, <<"binding_type">> => <<"custom_kv">>, <<"binding_name">> => <<"STATE">>, <<"config">> => #{<<"prefix">> => <<"demo:">>}},
    ?assertEqual({ok, true}, workerd_rpc_bindings:invoke(KvBase#{<<"method">> => <<"put">>, <<"args">> => [<<"k1">>, <<"val1">>]})),
    ?assertEqual({ok, <<"val1">>}, workerd_rpc_bindings:invoke(KvBase#{<<"method">> => <<"get">>, <<"args">> => [<<"k1">>]})),
    ?assertEqual({ok, 1}, workerd_rpc_bindings:invoke(KvBase#{<<"method">> => <<"incr">>, <<"args">> => [<<"hits">>, 1]})),
    ?assertEqual({ok, 6}, workerd_rpc_bindings:invoke(KvBase#{<<"method">> => <<"incr">>, <<"args">> => [<<"hits">>, 5]})),
    {ok, Keys} = workerd_rpc_bindings:invoke(KvBase#{<<"method">> => <<"list">>, <<"args">> => []}),
    ?assertEqual([<<"hits">>, <<"k1">>], Keys),
    ?assertEqual({ok, true}, workerd_rpc_bindings:invoke(KvBase#{<<"method">> => <<"delete">>, <<"args">> => [<<"k1">>]})),
    ?assertEqual({ok, null}, workerd_rpc_bindings:invoke(KvBase#{<<"method">> => <<"get">>, <<"args">> => [<<"k1">>]})),

    %% 3. PubSub provider
    PsBase = #{<<"worker">> => <<"w1">>, <<"binding_type">> => <<"custom_pubsub">>, <<"binding_name">> => <<"BUS">>},
    {ok, Pub1} = workerd_rpc_bindings:invoke(PsBase#{<<"method">> => <<"publish">>, <<"args">> => [<<"orders">>, #{<<"id">> => 1}]}),
    ?assertEqual(true, maps:get(<<"published">>, Pub1)),
    ?assertEqual(1, maps:get(<<"seq">>, Pub1)),
    {ok, Hist} = workerd_rpc_bindings:invoke(PsBase#{<<"method">> => <<"history">>, <<"args">> => [<<"orders">>, 10]}),
    ?assertEqual(1, length(Hist)),
    {ok, Topics} = workerd_rpc_bindings:invoke(PsBase#{<<"method">> => <<"topics">>, <<"args">> => []}),
    ?assert(lists:member(<<"orders">>, Topics)),

    %% 4. Redis memory:// fallback provider
    RdBase = #{<<"worker">> => <<"w1">>, <<"binding_type">> => <<"custom_redis">>, <<"binding_name">> => <<"CACHE">>},
    ?assertEqual({ok, <<"OK">>}, workerd_rpc_bindings:invoke(RdBase#{<<"method">> => <<"set">>, <<"args">> => [<<"r1">>, <<"rv1">>]})),
    ?assertEqual({ok, <<"rv1">>}, workerd_rpc_bindings:invoke(RdBase#{<<"method">> => <<"get">>, <<"args">> => [<<"r1">>]})),
    ?assertEqual({ok, 1}, workerd_rpc_bindings:invoke(RdBase#{<<"method">> => <<"incr">>, <<"args">> => [<<"rcnt">>]})),
    ?assertEqual({ok, 1}, workerd_rpc_bindings:invoke(RdBase#{<<"method">> => <<"del">>, <<"args">> => [<<"r1">>]})),
    ?assertEqual({ok, <<"PONG">>}, workerd_rpc_bindings:invoke(RdBase#{<<"method">> => <<"cmd">>, <<"args">> => [<<"PING">>]})),

    %% 5. Unknown binding & unknown method errors
    ?assertMatch({error, <<"binding_not_found">>, _}, workerd_rpc_bindings:invoke(#{<<"binding_type">> => <<"nope">>, <<"method">> => <<"x">>})),
    ?assertMatch({error, <<"unknown_method">>, _}, workerd_rpc_bindings:invoke(#{<<"binding_type">> => <<"custom_echo">>, <<"method">> => <<"nope">>})).

check_provider_fault_isolation() ->
    {ok, _} = workerd_rpc_registry:binding_register(#{
        <<"binding_type">> => <<"test_faulty">>,
        <<"namespace">> => <<"default">>,
        <<"provider">> => #{
            <<"kind">> => <<"workerd_rpc_unit_tests">>,
            <<"timeout_ms">> => 150
        }
    }),
    ?assertEqual(
        {ok, #{<<"custom_mod">> => true, <<"args">> => [1]}},
        workerd_rpc_bindings:invoke(#{<<"binding_type">> => <<"test_faulty">>, <<"method">> => <<"ok">>, <<"args">> => [1]})
    ),
    ?assertMatch(
        {error, <<"provider_error">>, _},
        workerd_rpc_bindings:invoke(#{<<"binding_type">> => <<"test_faulty">>, <<"method">> => <<"crash">>, <<"args">> => []})
    ),
    ?assertMatch(
        {error, <<"provider_timeout">>, _},
        workerd_rpc_bindings:invoke(#{<<"binding_type">> => <<"test_faulty">>, <<"method">> => <<"sleep">>, <<"args">> => [2000]})
    ),
    ok = workerd_rpc_registry:binding_unregister(<<"default">>, <<"test_faulty">>).

check_async_peer_discovery_nonblocking() ->
    %% Configure an unresolvable/unreachable peer and trigger discover_peers directly;
    %% registry gen_server calls MUST remain responsive (< 500ms) while discovery runs async.
    application:set_env(workerd_rpc, peers, ['workerd_rpc@192.0.2.1']),
    try
        whereis(workerd_rpc_registry) ! discover_peers,
        T0 = erlang:monotonic_time(millisecond),
        {ok, 1} = workerd_rpc_registry:kv_incr(<<"nonblock-ns">>, <<"hits">>, 1),
        Elapsed = erlang:monotonic_time(millisecond) - T0,
        ?assert(Elapsed < 500)
    after
        application:set_env(workerd_rpc, peers, [])
    end.

check_tail_ring_buffer_and_pubsub() ->
    ok = workerd_rpc_tail:subscribe(<<"ring-worker">>, self()),
    Events = [#{<<"seq">> => I, <<"outcome">> => <<"ok">>} || I <- lists:seq(1, 8)],
    {ok, 8, Subs} = workerd_rpc_tail:publish(<<"ring-worker">>, <<"default">>, Events),
    ?assert(Subs >= 1),

    %% Should receive all 8 live events on pg
    Received = [receive {tail_event, <<"ring-worker">>, Ev} -> maps:get(<<"seq">>, Ev) after 1000 -> timeout end || _ <- lists:seq(1, 8)],
    ?assertEqual(lists:seq(1, 8), Received),

    %% Ring buffer size was configured to 5 in setup -> only last 5 retained
    Hist = workerd_rpc_tail:history(<<"ring-worker">>, 50),
    ?assertEqual([4, 5, 6, 7, 8], [maps:get(<<"seq">>, E) || E <- Hist]),
    ok = workerd_rpc_tail:unsubscribe(<<"ring-worker">>, self()).
