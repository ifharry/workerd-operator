-module(workerd_rpc_phase6_tests).
-include_lib("eunit/include/eunit.hrl").

%%%===================================================================
%%% Phase 6 Core EUnit Suite:
%%%   1. 26-Binding Native Plugin Auto-Discovery & Feature Gating
%%%   2. Custom Domains, Custom Routes & Cloudflare Precedence Matching
%%%   3. Isolate Concurrency Autoscaling & Live Latency Percentiles
%%%===================================================================

phase6_test_() ->
    {setup,
     fun() ->
         _ = application:load(workerd_rpc),
         application:set_env(workerd_rpc, tcp_port, 0),
         application:set_env(workerd_rpc, http_port, 0),
         application:set_env(workerd_rpc, auth_token, <<>>),
         application:set_env(workerd_rpc, public_domain, <<"edge.workerd.local">>),
         {ok, _} = application:ensure_all_started(workerd_rpc),
         {workerd_rpc_tcp:port(), workerd_rpc_http:port()}
     end,
     fun(_Ports) ->
         application:stop(workerd_rpc),
         application:set_env(workerd_rpc, public_domain, <<>>)
     end,
     fun({TcpPort, HttpPort}) ->
         [
             {"26-binding catalog & BINDINGS_CONFIG_JSON / BINDING_*_ENABLED gating",
              fun() -> test_catalog_and_feature_gating(TcpPort, HttpPort) end},
             {"Native plugin auto-discovery, HTTP/TCP dispatch, usage_count & 403 gating",
              fun() -> test_plugin_autodiscovery_and_dispatch(TcpPort, HttpPort) end},
             {"Custom domains, wildcard custom routes & 4-tier Cloudflare precedence",
              fun() -> test_custom_domains_routes_and_precedence(TcpPort, HttpPort) end},
             {"Isolate concurrency scale-up, cooldown scale-down & latency percentiles",
              fun() -> test_isolate_autoscaler_and_metrics(TcpPort, HttpPort) end}
         ]
     end}.

%%%===================================================================
%%% 1. 26-Binding Catalog & Feature Gating
%%%===================================================================

test_catalog_and_feature_gating(TcpPort, HttpPort) ->
    clear_binding_env_vars(),
    try
        %% TCP binding.catalog must return all 26 official bindings
        Resp = tcp_rpc(TcpPort, <<"binding.catalog">>, #{}),
        ?assertEqual(true, maps:get(<<"ok">>, Resp)),
        Result = maps:get(<<"result">>, Resp),
        Bindings = maps:get(<<"bindings">>, Result),
        ?assertEqual(26, length(Bindings)),
        ?assertEqual(26, maps:get(<<"total_count">>, Result)),
        ?assertEqual(26, maps:get(<<"enabled_count">>, Result)),

        %% Verify every required field exists on every entry
        Keys = [maps:get(<<"key">>, B) || B <- Bindings],
        Expected26 = lists:sort([
            <<"ai">>, <<"ai_search">>, <<"analytics_engine">>, <<"analytics_sql">>,
            <<"assets">>, <<"browser_run">>, <<"d1">>, <<"dispatcher">>,
            <<"durable_objects">>, <<"worker_loader">>, <<"vars">>, <<"hyperdrive">>,
            <<"images">>, <<"kv">>, <<"media">>, <<"mtls">>,
            <<"queues">>, <<"r2">>, <<"rate_limiting">>, <<"secrets">>,
            <<"secrets_store">>, <<"services">>, <<"stream">>, <<"vectorize">>,
            <<"version_metadata">>, <<"workflows">>
        ]),
        ?assertEqual(Expected26, lists:sort(Keys)),

        lists:foreach(
            fun(B) ->
                ?assert(maps:is_key(<<"enabled">>, B)),
                ?assert(maps:is_key(<<"category">>, B)),
                ?assert(maps:is_key(<<"implemented">>, B)),
                ?assert(maps:is_key(<<"wrangler_type">>, B)),
                ?assert(maps:is_key(<<"wrangler_types">>, B)),
                ?assert(maps:is_key(<<"description">>, B)),
                ?assert(maps:is_key(<<"usage_count">>, B)),
                ?assert(maps:is_key(<<"helm_flag">>, B)),
                ?assertEqual(true, maps:get(<<"enabled">>, B))
            end,
            Bindings
        ),

        %% 12 Phase 4/5 core bindings are implemented by default
        CoreKeys = [
            <<"analytics_engine">>, <<"assets">>, <<"d1">>, <<"durable_objects">>,
            <<"vars">>, <<"hyperdrive">>, <<"kv">>, <<"queues">>,
            <<"r2">>, <<"rate_limiting">>, <<"secrets">>, <<"services">>
        ],
        lists:foreach(
            fun(K) ->
                {ok, Entry} = workerd_native_bindings:get_binding(K),
                ?assertEqual(true, maps:get(<<"implemented">>, Entry))
            end,
            CoreKeys
        ),

        %% Feature gating via BINDINGS_CONFIG_JSON + per-binding env var override precedence
        true = os:putenv("BINDINGS_CONFIG_JSON", "{\"ai\":{\"enabled\":false},\"stream\":{\"enabled\":false}}"),
        true = os:putenv("BINDING_AI_ENABLED", "true"),
        true = os:putenv("BINDING_VECTORIZE_ENABLED", "false"),

        %% HTTP GET /rpc/v1/bindings/catalog reflects live gating
        {200, CatJson} = http_json(get, HttpPort, "/rpc/v1/bindings/catalog", <<>>),
        ?assertEqual(true, maps:get(<<"ok">>, CatJson)),
        ?assertEqual(26, maps:get(<<"total_count">>, CatJson)),
        ?assertEqual(24, maps:get(<<"enabled_count">>, CatJson)),

        CatByKey = maps:from_list([{maps:get(<<"key">>, E), E} || E <- maps:get(<<"bindings">>, CatJson)]),
        ?assertEqual(true, maps:get(<<"enabled">>, maps:get(<<"ai">>, CatByKey))),
        ?assertEqual(false, maps:get(<<"enabled">>, maps:get(<<"stream">>, CatByKey))),
        ?assertEqual(false, maps:get(<<"enabled">>, maps:get(<<"vectorize">>, CatByKey))),
        ?assertEqual(true, maps:get(<<"enabled">>, maps:get(<<"kv">>, CatByKey))),

        %% Category & only_enabled query filters
        {200, MediaCat} = http_json(get, HttpPort, "/rpc/v1/bindings/catalog?category=Media&only_enabled=true", <<>>),
        MediaKeys = [maps:get(<<"key">>, E) || E <- maps:get(<<"bindings">>, MediaCat)],
        ?assertEqual([<<"images">>, <<"media">>], MediaKeys),

        %% Disabled binding returns HTTP 403 binding_disabled
        {403, DisHttp} = http_json(post, HttpPort, "/rpc/v1/native/vectorize/query", <<"{\"vector\":[1,2]}">>),
        ?assertEqual(false, maps:get(<<"ok">>, DisHttp)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, DisHttp))),

        %% Disabled binding over TCP binding.native_call returns binding_disabled
        DisTcp = tcp_rpc(TcpPort, <<"binding.native_call">>, #{
            <<"key">> => <<"stream">>,
            <<"op">> => <<"list">>,
            <<"payload">> => #{}
        }),
        ?assertEqual(false, maps:get(<<"ok">>, DisTcp)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, DisTcp)))
    after
        clear_binding_env_vars()
    end.

%%%===================================================================
%%% 2. Native Binding Plugin Auto-Discovery & Dispatch
%%%===================================================================

test_plugin_autodiscovery_and_dispatch(TcpPort, HttpPort) ->
    clear_binding_env_vars(),
    ModName = workerd_binding_phase6_dummy,
    KeyBin = <<"phase6_dummy">>,
    %% Dynamically compile & load a real -behaviour(workerd_native_binding) plugin module
    %% (no file written to src/bindings/ — 100% clean in-memory test module!)
    ok = load_test_native_plugin(ModName, KeyBin),
    try
        true = os:putenv("BINDINGS_CONFIG_JSON", "{\"phase6_dummy\":{\"enabled\":true,\"upstreamURL\":\"http://local-mock\"}}"),
        {ok, Count} = workerd_native_bindings:refresh(),
        ?assert(Count >= 27),

        %% Catalog now reports phase6_dummy as implemented=true with stats resource_count=7
        {ok, DummyEntry} = workerd_native_bindings:get_binding(KeyBin),
        ?assertEqual(true, maps:get(<<"implemented">>, DummyEntry)),
        ?assertEqual(true, maps:get(<<"enabled">>, DummyEntry)),
        ?assertEqual(7, maps:get(<<"resource_count">>, DummyEntry)),
        ?assertEqual(0, maps:get(<<"usage_count">>, DummyEntry)),

        %% Verify init/1 was invoked with binding config
        InitResp = tcp_rpc(TcpPort, <<"binding.native_call">>, #{
            <<"key">> => KeyBin,
            <<"op">> => <<"get_init_config">>,
            <<"payload">> => #{}
        }),
        ?assertEqual(true, maps:get(<<"ok">>, InitResp)),
        InitCfg = maps:get(<<"result">>, InitResp),
        ?assertEqual(<<"http://local-mock">>, maps:get(<<"upstreamURL">>, InitCfg)),

        %% HTTP POST /rpc/v1/native/phase6_dummy/run dispatches to handle_rpc/3
        {200, RunResp} = http_json(post, HttpPort, "/rpc/v1/native/phase6_dummy/run",
            <<"{\"model\":\"@cf/test/echo\",\"prompt\":\"hello phase 6\"}">>),
        ?assertEqual(true, maps:get(<<"ok">>, RunResp)),
        RunRes = maps:get(<<"result">>, RunResp),
        ?assertEqual(<<"echo:hello phase 6">>, maps:get(<<"response">>, RunRes)),
        ?assertEqual(<<"@cf/test/echo">>, maps:get(<<"model">>, RunRes)),

        %% Optional handle_http/5 handles non-POST / multi-segment paths
        {200, RawHttpBody} = http_raw(get, HttpPort, "/rpc/v1/native/phase6_dummy/models/list", <<>>),
        ?assertEqual(<<"custom-http:GET:models/list">>, RawHttpBody),

        %% usage_count incremented (3 calls above)
        {ok, DummyEntryAfter} = workerd_native_bindings:get_binding(KeyBin),
        ?assertEqual(3, maps:get(<<"usage_count">>, DummyEntryAfter)),

        %% Fault isolation: crashing plugin op does not crash workerd_native_bindings
        CrashResp = tcp_rpc(TcpPort, <<"native_binding.invoke">>, #{
            <<"key">> => KeyBin,
            <<"op">> => <<"crash">>,
            <<"payload">> => #{}
        }),
        ?assertEqual(false, maps:get(<<"ok">>, CrashResp)),
        ?assertEqual(<<"plugin_error">>, maps:get(<<"code">>, maps:get(<<"error">>, CrashResp))),

        %% downstream_not_configured maps cleanly to HTTP 412 Precondition Failed
        {412, DownHttp} = http_json(post, HttpPort, "/rpc/v1/native/phase6_dummy/unconfigured", <<"{}">>),
        ?assertEqual(false, maps:get(<<"ok">>, DownHttp)),
        ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, DownHttp))),

        %% Disable phase6_dummy dynamically via BINDING_PHASE6_DUMMY_ENABLED=false -> HTTP 403 + TCP binding_disabled
        true = os:putenv("BINDING_PHASE6_DUMMY_ENABLED", "false"),
        {403, BlockedHttp} = http_json(post, HttpPort, "/rpc/v1/native/phase6_dummy/run", <<"{\"prompt\":\"nope\"}">>),
        ?assertEqual(false, maps:get(<<"ok">>, BlockedHttp)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, BlockedHttp))),

        BlockedTcp = tcp_rpc(TcpPort, <<"binding.native_call">>, #{
            <<"key">> => KeyBin,
            <<"op">> => <<"run">>,
            <<"payload">> => #{}
        }),
        ?assertEqual(false, maps:get(<<"ok">>, BlockedTcp)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, BlockedTcp)))
    after
        clear_binding_env_vars(),
        try ets:delete(workerd_binding_ai_test_tab) catch _:_ -> ok end,
        code:purge(ModName),
        code:delete(ModName),
        _ = workerd_native_bindings:refresh()
    end.

%%%===================================================================
%%% 3. Custom Domains, Custom Routes & 4-Tier Cloudflare Precedence
%%%===================================================================

test_custom_domains_routes_and_precedence(TcpPort, HttpPort) ->
    %% Register worker routes
    Workers = [<<"dom-worker">>, <<"prio-worker">>, <<"exact-route-worker">>,
               <<"wild-route-worker">>, <<"health-worker">>, <<"sub-worker">>, <<"path-worker">>],
    lists:foreach(
        fun(W) ->
            R = tcp_rpc(TcpPort, <<"route.upsert">>, #{
                <<"worker">> => W,
                <<"namespace">> => <<"default">>,
                <<"service_url">> => <<"http://worker-", W/binary, ":8080">>,
                <<"ready">> => true
            }),
            ?assertEqual(true, maps:get(<<"ok">>, R))
        end,
        Workers
    ),

    %% 1. Custom Domain upsert + conflict enforcement + override
    DomUpsert = tcp_rpc(TcpPort, <<"domain.upsert">>, #{
        <<"hostname">> => <<"API.Example.COM">>,
        <<"worker">> => <<"dom-worker">>,
        <<"zone_name">> => <<"example.com">>,
        <<"tls_secret">> => <<"acme-api-tls">>
    }),
    ?assertEqual(true, maps:get(<<"ok">>, DomUpsert)),
    Dom = maps:get(<<"domain">>, maps:get(<<"result">>, DomUpsert)),
    ?assertEqual(<<"api.example.com">>, maps:get(<<"hostname">>, Dom)),
    ?assertEqual(<<"acme-api-tls">>, maps:get(<<"tls_secret">>, Dom)),
    ?assertEqual(<<"active">>, maps:get(<<"status">>, Dom)),

    %% Conflict when another worker tries to bind same hostname without override
    Conflict = tcp_rpc(TcpPort, <<"domain.upsert">>, #{
        <<"hostname">> => <<"api.example.com">>,
        <<"worker">> => <<"other-worker">>
    }),
    ?assertEqual(false, maps:get(<<"ok">>, Conflict)),
    ?assertEqual(<<"domain_conflict">>, maps:get(<<"code">>, maps:get(<<"error">>, Conflict))),

    %% List custom domains
    DomList = tcp_rpc(TcpPort, <<"domain.list">>, #{<<"worker">> => <<"dom-worker">>}),
    ?assertEqual(1, length(maps:get(<<"domains">>, maps:get(<<"result">>, DomList)))),

    %% 2. Custom Route patterns (testing both route.pattern_upsert and route_pattern.upsert)
    R1 = tcp_rpc(TcpPort, <<"route.pattern_upsert">>, #{
        <<"pattern">> => <<"*.example.com/api/*">>,
        <<"worker">> => <<"wild-route-worker">>,
        <<"zone_name">> => <<"example.com">>,
        <<"priority">> => 100
    }),
    ?assertEqual(true, maps:get(<<"ok">>, R1)),
    R1Id = maps:get(<<"id">>, maps:get(<<"route">>, maps:get(<<"result">>, R1))),

    R2 = tcp_rpc(TcpPort, <<"route_pattern.upsert">>, #{
        <<"pattern">> => <<"app.example.com/api/v1/*">>,
        <<"worker">> => <<"exact-route-worker">>,
        <<"zone_name">> => <<"example.com">>,
        <<"priority">> => 100
    }),
    ?assertEqual(true, maps:get(<<"ok">>, R2)),

    R3 = tcp_rpc(TcpPort, <<"route.pattern_upsert">>, #{
        <<"pattern">> => <<"*.example.com/api/urgent/*">>,
        <<"worker">> => <<"prio-worker">>,
        <<"zone_name">> => <<"example.com">>,
        <<"priority">> => 10
    }),
    ?assertEqual(true, maps:get(<<"ok">>, R3)),

    R4 = tcp_rpc(TcpPort, <<"route.pattern_upsert">>, #{
        <<"pattern">> => <<"*/health">>,
        <<"worker">> => <<"health-worker">>,
        <<"priority">> => 50
    }),
    ?assertEqual(true, maps:get(<<"ok">>, R4)),

    %% Also add a custom route for api.example.com/* to prove Custom Domain STILL wins (Tier 1 > Tier 2)
    R5 = tcp_rpc(TcpPort, <<"route.pattern_upsert">>, #{
        <<"pattern">> => <<"api.example.com/*">>,
        <<"worker">> => <<"wild-route-worker">>,
        <<"priority">> => 1
    }),
    ?assertEqual(true, maps:get(<<"ok">>, R5)),

    %% --- Precedence Assertions ---

    %% Tier 1: Exact Custom Domain beats even priority=1 Custom Route + subdomain + /w/
    M1 = tcp_rpc(TcpPort, <<"route.match">>, #{
        <<"host">> => <<"API.EXAMPLE.COM:443">>,
        <<"path">> => <<"/w/path-worker/anything">>
    }),
    M1Res = maps:get(<<"result">>, M1),
    ?assertEqual(true, maps:get(<<"matched">>, M1Res)),
    ?assertEqual(<<"custom_domain">>, maps:get(<<"match_type">>, M1Res)),
    ?assertEqual(<<"dom-worker">>, maps:get(<<"worker">>, M1Res)),

    %% Tier 2a: Priority 10 wildcard route beats priority 100 exact-host route
    {200, M2} = http_json(get, HttpPort, "/rpc/v1/route/match?host=app.example.com&path=/api/urgent/ping", <<>>),
    ?assertEqual(true, maps:get(<<"matched">>, M2)),
    ?assertEqual(<<"custom_route">>, maps:get(<<"match_type">>, M2)),
    ?assertEqual(<<"prio-worker">>, maps:get(<<"worker">>, M2)),

    %% Tier 2b: Same priority (100) -> exact host + longer literal prefix beats wildcard host
    {200, M3} = http_json(get, HttpPort, "/rpc/v1/route/match?host=app.example.com&path=/api/v1/orders", <<>>),
    ?assertEqual(true, maps:get(<<"matched">>, M3)),
    ?assertEqual(<<"custom_route">>, maps:get(<<"match_type">>, M3)),
    ?assertEqual(<<"exact-route-worker">>, maps:get(<<"worker">>, M3)),

    %% Tier 2c: Wildcard host route matches another subdomain
    {200, M4} = http_json(get, HttpPort, "/rpc/v1/route/match?host=other.example.com&path=/api/v2/items", <<>>),
    ?assertEqual(true, maps:get(<<"matched">>, M4)),
    ?assertEqual(<<"wild-route-worker">>, maps:get(<<"worker">>, M4)),

    %% Tier 2d: Global wildcard host */health matches any host
    {200, M5} = http_json(get, HttpPort, "/rpc/v1/route/match?host=random.host.io&path=/health", <<>>),
    ?assertEqual(true, maps:get(<<"matched">>, M5)),
    ?assertEqual(<<"health-worker">>, maps:get(<<"worker">>, M5)),

    %% Tier 3: Worker subdomain (<worker>.<domain>) beats /w/ fallback
    {200, M6} = http_json(get, HttpPort, "/rpc/v1/route/match?host=sub-worker.edge.workerd.local&path=/hello", <<>>),
    ?assertEqual(true, maps:get(<<"matched">>, M6)),
    ?assertEqual(<<"subdomain">>, maps:get(<<"match_type">>, M6)),
    ?assertEqual(<<"sub-worker">>, maps:get(<<"worker">>, M6)),

    %% Tier 4: Path prefix (/w/<worker>/*) on bare host
    {200, M7} = http_json(get, HttpPort, "/rpc/v1/route/match?host=localhost:8787&path=/w/path-worker/items/42", <<>>),
    ?assertEqual(true, maps:get(<<"matched">>, M7)),
    ?assertEqual(<<"path_prefix">>, maps:get(<<"match_type">>, M7)),
    ?assertEqual(<<"path-worker">>, maps:get(<<"worker">>, M7)),
    ?assertEqual(<<"/items/42">>, maps:get(<<"stripped_path">>, M7)),

    %% No match
    {200, M8} = http_json(get, HttpPort, "/rpc/v1/route/match?host=unknown.invalid&path=/nope", <<>>),
    ?assertEqual(false, maps:get(<<"matched">>, M8)),

    %% Cleanup & delete verification
    DelDom = tcp_rpc(TcpPort, <<"domain.delete">>, #{<<"hostname">> => <<"api.example.com">>}),
    ?assertEqual(true, maps:get(<<"deleted">>, maps:get(<<"result">>, DelDom))),
    DelRt = tcp_rpc(TcpPort, <<"route.pattern_delete">>, #{<<"id">> => R1Id}),
    ?assertEqual(true, maps:get(<<"deleted">>, maps:get(<<"result">>, DelRt))),

    %% After deleting custom domain, api.example.com falls through to R5 (custom_route)
    M9 = tcp_rpc(TcpPort, <<"route.match">>, #{<<"host">> => <<"api.example.com">>, <<"path">> => <<"/test">>}),
    ?assertEqual(<<"custom_route">>, maps:get(<<"match_type">>, maps:get(<<"result">>, M9))),
    ?assertEqual(<<"wild-route-worker">>, maps:get(<<"worker">>, maps:get(<<"result">>, M9))).

%%%===================================================================
%%% 4. Isolate Concurrency Autoscaler & Live Latency Percentiles
%%%===================================================================

test_isolate_autoscaler_and_metrics(TcpPort, HttpPort) ->
    Worker = <<"autoscale-demo">>,
    BaseT = 1765220000000,

    %% Set scaling policy via HTTP PUT /rpc/v1/scaling/:worker
    PolicyBody = workerd_rpc_config:json_encode(#{
        <<"min_isolates">> => 1,
        <<"max_isolates">> => 5,
        <<"max_requests_per_isolate">> => 10,
        <<"scale_up_threshold_pct">> => 75,
        <<"scale_down_cooldown_seconds">> => 30,
        <<"target_concurrency">> => 0,
        <<"now_ms">> => BaseT
    }),
    {200, PutResp} = http_json(put, HttpPort, "/rpc/v1/scaling/autoscale-demo", PolicyBody),
    ?assertEqual(true, maps:get(<<"ok">>, PutResp)),
    Policy = maps:get(<<"policy">>, PutResp),
    ?assertEqual(1, maps:get(<<"min_isolates">>, Policy)),
    ?assertEqual(5, maps:get(<<"max_isolates">>, Policy)),
    ?assertEqual(10, maps:get(<<"max_requests_per_isolate">>, Policy)),

    %% Verify TCP scaling.get_policy
    GetPol = tcp_rpc(TcpPort, <<"scaling.get_policy">>, #{<<"worker">> => Worker}),
    ?assertEqual(75, maps:get(<<"scale_up_threshold_pct">>, maps:get(<<"policy">>, maps:get(<<"result">>, GetPol)))),

    %% Below threshold: in_flight=5 (50% < 75%) -> stays at 1 isolate
    S1 = maps:get(<<"result">>, tcp_rpc(TcpPort, <<"scaling.record_request">>, #{
        <<"worker">> => Worker,
        <<"in_flight">> => 5,
        <<"now_ms">> => BaseT + 1000
    })),
    ?assertEqual(1, maps:get(<<"active_isolates">>, S1)),
    ?assertEqual(1, maps:get(<<"desired_isolates">>, S1)),

    %% Cross threshold: in_flight=8 (80% >= 75%) -> immediate scale-up 1 -> 2
    S2 = maps:get(<<"result">>, tcp_rpc(TcpPort, <<"scaling.record_request">>, #{
        <<"worker">> => Worker,
        <<"in_flight">> => 8,
        <<"now_ms">> => BaseT + 2000
    })),
    ?assertEqual(2, maps:get(<<"active_isolates">>, S2)),
    ?assertEqual(2, maps:get(<<"desired_isolates">>, S2)),
    ?assertEqual(1, length(maps:get(<<"scale_events">>, S2))),

    %% Heavy spike: in_flight=25 (effective max = 7 -> ceil(25/7) = 4) -> scale-up 2 -> 4
    S3 = maps:get(<<"result">>, tcp_rpc(TcpPort, <<"scaling.record_request">>, #{
        <<"worker">> => Worker,
        <<"in_flight">> => 25,
        <<"now_ms">> => BaseT + 3000
    })),
    ?assertEqual(4, maps:get(<<"active_isolates">>, S3)),
    ?assertEqual(4, maps:get(<<"desired_isolates">>, S3)),

    %% Extreme spike: in_flight=100 -> clamped to max_isolates=5
    S4 = maps:get(<<"result">>, tcp_rpc(TcpPort, <<"scaling.record_request">>, #{
        <<"worker">> => Worker,
        <<"in_flight">> => 100,
        <<"now_ms">> => BaseT + 4000
    })),
    ?assertEqual(5, maps:get(<<"active_isolates">>, S4)),
    ?assertEqual(5, maps:get(<<"desired_isolates">>, S4)),

    %% Cooldown protection: drop in_flight to 0 only 10s after last scale (< 30s cooldown) -> stays at 5!
    S5 = maps:get(<<"result">>, tcp_rpc(TcpPort, <<"scaling.record_request">>, #{
        <<"worker">> => Worker,
        <<"in_flight">> => 0,
        <<"now_ms">> => BaseT + 14000
    })),
    ?assertEqual(5, maps:get(<<"active_isolates">>, S5)),
    ?assertEqual(5, maps:get(<<"desired_isolates">>, S5)),

    %% After cooldown (35s after last scale at BaseT+4000 -> BaseT+39000): scales down cleanly to min_isolates=1!
    S6 = maps:get(<<"result">>, tcp_rpc(TcpPort, <<"scaling.record_request">>, #{
        <<"worker">> => Worker,
        <<"in_flight">> => 0,
        <<"now_ms">> => BaseT + 39000
    })),
    ?assertEqual(1, maps:get(<<"active_isolates">>, S6)),
    ?assertEqual(1, maps:get(<<"desired_isolates">>, S6)),
    ?assertEqual(4, length(maps:get(<<"scale_events">>, S6))),

    %% Scale-to-zero wake-up test (min_isolates = 0)
    ZWorker = <<"zero-scale-worker">>,
    _ = tcp_rpc(TcpPort, <<"scaling.set_policy">>, #{
        <<"worker">> => ZWorker,
        <<"min_isolates">> => 0,
        <<"max_isolates">> => 4,
        <<"max_requests_per_isolate">> => 10,
        <<"now_ms">> => BaseT
    }),
    Z0 = maps:get(<<"result">>, tcp_rpc(TcpPort, <<"scaling.status">>, #{<<"worker">> => ZWorker})),
    ?assertEqual(0, maps:get(<<"active_isolates">>, Z0)),
    Z1 = maps:get(<<"result">>, tcp_rpc(TcpPort, <<"scaling.record_request">>, #{
        <<"worker">> => ZWorker,
        <<"action">> => <<"start">>,
        <<"now_ms">> => BaseT + 100
    })),
    ?assertEqual(1, maps:get(<<"in_flight">>, Z1)),
    ?assertEqual(1, maps:get(<<"active_isolates">>, Z1)),
    ?assertEqual(1, maps:get(<<"desired_isolates">>, Z1)),

    %% Exact p50 / p95 / p99 latency percentiles + error counting over 100 completed requests
    MWorker = <<"metrics-worker">>,
    lists:foreach(
        fun(I) ->
            IsErr = I > 95, %% 5 errors out of 100 -> 5.0%
            _ = tcp_rpc(TcpPort, <<"scaling.record_request">>, #{
                <<"worker">> => MWorker,
                <<"latency_ms">> => I,
                <<"error">> => IsErr,
                <<"in_flight">> => 0,
                <<"now_ms">> => BaseT + I * 10
            })
        end,
        lists:seq(1, 100)
    ),
    {200, Metrics} = http_json(get, HttpPort, "/rpc/v1/metrics/metrics-worker", <<>>),
    ?assertEqual(true, maps:get(<<"ok">>, Metrics)),
    ?assertEqual(100, maps:get(<<"total_requests">>, Metrics)),
    ?assertEqual(5, maps:get(<<"error_count">>, Metrics)),
    ?assertEqual(5.0, maps:get(<<"error_rate_pct">>, Metrics)),
    ?assertEqual(50.0, maps:get(<<"p50_ms">>, Metrics)),
    ?assertEqual(95.0, maps:get(<<"p95_ms">>, Metrics)),
    ?assertEqual(99.0, maps:get(<<"p99_ms">>, Metrics)),
    ?assert(length(maps:get(<<"series">>, Metrics)) >= 1).

%%%===================================================================
%%% Test Helpers & Dynamic Plugin Compiler
%%%===================================================================

clear_binding_env_vars() ->
    _ = os:unsetenv("BINDINGS_CONFIG_JSON"),
    _ = os:unsetenv("BINDING_AI_ENABLED"),
    _ = os:unsetenv("BINDING_PHASE6_DUMMY_ENABLED"),
    _ = os:unsetenv("BINDING_STREAM_ENABLED"),
    _ = os:unsetenv("BINDING_VECTORIZE_ENABLED"),
    ok.

load_test_native_plugin(ModName, KeyBin) ->
    Src = lists:flatten(io_lib:format(
        "-module(~p).\n"
        "-behaviour(workerd_native_binding).\n"
        "-export([info/0, init/1, handle_rpc/3, handle_http/5, stats/0]).\n"
        "info() ->\n"
        "    #{\n"
        "        key => <<\"~s\">>,\n"
        "        name => <<\"AI\">>,\n"
        "        wrangler_types => [<<\"ai\">>],\n"
        "        category => <<\"AI & ML\">>,\n"
        "        description => <<\"Test dynamically loaded AI plugin\">>,\n"
        "        toml_block => <<\"[ai]\">>,\n"
        "        docs_url => <<\"https://developers.cloudflare.com/workers-ai/\">>,\n"
        "        default_enabled => true,\n"
        "        methods => [<<\"run\">>, <<\"get_init_config\">>, <<\"crash\">>]\n"
        "    }.\n"
        "init(Cfg) ->\n"
        "    case ets:whereis(workerd_binding_ai_test_tab) of\n"
        "        undefined -> ets:new(workerd_binding_ai_test_tab, [named_table, public, set]);\n"
        "        _ -> ok\n"
        "    end,\n"
        "    ets:insert(workerd_binding_ai_test_tab, {init_cfg, Cfg}),\n"
        "    ok.\n"
        "handle_rpc(<<\"get_init_config\">>, _Payload, _Meta) ->\n"
        "    [{init_cfg, Cfg}] = ets:lookup(workerd_binding_ai_test_tab, init_cfg),\n"
        "    {ok, Cfg};\n"
        "handle_rpc(<<\"run\">>, Payload, _Meta) ->\n"
        "    Prompt = maps:get(<<\"prompt\">>, Payload, <<>>),\n"
        "    Model = maps:get(<<\"model\">>, Payload, <<\"default\">>),\n"
        "    {ok, #{<<\"model\">> => Model, <<\"response\">> => <<\"echo:\", Prompt/binary>>}};\n"
        "handle_rpc(<<\"crash\">>, _Payload, _Meta) ->\n"
        "    error(deliberate_plugin_crash);\n"
        "handle_rpc(<<\"unconfigured\">>, _Payload, _Meta) ->\n"
        "    {error, <<\"downstream_not_configured\">>, <<\"Configure AI downstream endpoint\">>};\n"
        "handle_rpc(Op, _Payload, _Meta) ->\n"
        "    {error, <<\"unknown_op\">>, Op}.\n"
        "handle_http(Method, SubPath, _Headers, _Body, _Meta) ->\n"
        "    Joined = iolist_to_binary(lists:join(<<\"/\">>, SubPath)),\n"
        "    {reply, 200, [{<<\"Content-Type\">>, <<\"text/plain\">>}], <<\"custom-http:\", Method/binary, \":\", Joined/binary>>}.\n"
        "stats() ->\n"
        "    #{<<\"resource_count\">> => 7}.\n",
        [ModName, KeyBin]
    )),
    {ok, Tokens, _} = erl_scan:string(Src),
    Forms = parse_all_forms(Tokens, []),
    {ok, ModName, Bin} = compile:forms(Forms, [return_errors]),
    {module, ModName} = code:load_binary(ModName, atom_to_list(ModName) ++ ".erl", Bin),
    ok.

parse_all_forms([], Acc) ->
    lists:reverse(Acc);
parse_all_forms(Tokens, Acc) ->
    {FormTokens, Rest} = split_at_dot(Tokens, []),
    {ok, Form} = erl_parse:parse_form(FormTokens),
    parse_all_forms(Rest, [Form | Acc]).

split_at_dot([{dot, _} = Dot | Rest], Acc) ->
    {lists:reverse([Dot | Acc]), Rest};
split_at_dot([Tok | Rest], Acc) ->
    split_at_dot(Rest, [Tok | Acc]).

tcp_rpc(Port, Method, Params) ->
    {ok, Sock} = gen_tcp:connect("127.0.0.1", Port, [binary, {packet, 4}, {active, false}], 3000),
    try
        Req = workerd_rpc_config:json_encode(#{
            <<"id">> => <<"p6-test">>,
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

http_json(Method, Port, Path, Body) ->
    {Status, RespBody} = http_raw(Method, Port, Path, Body),
    {ok, Decoded} = workerd_rpc_config:json_decode(RespBody),
    {Status, Decoded}.

http_raw(get, Port, Path, _Body) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    {ok, {{_, Status, _}, _, RespBody}} =
        httpc:request(get, {Url, []}, [{timeout, 5000}], [{body_format, binary}]),
    {Status, RespBody};
http_raw(Method, Port, Path, Body) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    {ok, {{_, Status, _}, _, RespBody}} =
        httpc:request(Method, {Url, [], "application/json", Body}, [{timeout, 5000}], [{body_format, binary}]),
    {Status, RespBody}.
