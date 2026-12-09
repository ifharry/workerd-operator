-module(workerd_binding_version_metadata_tests).
-include_lib("eunit/include/eunit.hrl").

%%%===================================================================
%%% Unit Tests: info/0 & standalone behaviour contract
%%%===================================================================

info_contract_test() ->
    Info = workerd_binding_version_metadata:info(),
    ?assertEqual(<<"version_metadata">>, maps:get(key, Info)),
    ?assertEqual(<<"Version metadata">>, maps:get(name, Info)),
    ?assertEqual([<<"version_metadata">>], maps:get(wrangler_types, Info)),
    ?assertEqual(<<"Observability">>, maps:get(category, Info)),
    ?assertEqual(<<"[version_metadata]">>, maps:get(toml_block, Info)),
    ?assertEqual(true, maps:get(default_enabled, Info)),
    ?assertEqual(<<"in_isolate">>, maps:get(backend, Info)),
    ?assertEqual(false, maps:get(requires_downstream, Info)),
    ?assertEqual(true, maps:get(downstream_configured, Info)),
    ?assert(lists:member(<<"inspect">>, maps:get(methods, Info))).

%%%===================================================================
%%% Full Runtime Integration Tests (Auto-Discovery, Registry, HTTP, Gating)
%%%===================================================================

version_metadata_runtime_test_() ->
    {setup,
     fun() ->
         _ = application:load(workerd_rpc),
         application:set_env(workerd_rpc, tcp_port, 0),
         application:set_env(workerd_rpc, http_port, 0),
         application:set_env(workerd_rpc, auth_token, <<>>),
         application:set_env(workerd_rpc, federation_peers, []),
         {ok, _} = application:ensure_all_started(workerd_rpc),
         #{http_port => workerd_rpc_http:port()}
     end,
     fun(_Ctx) ->
         clear_env(),
         try ets:delete_all_objects(workerd_binding_version_metadata_tab) catch _:_ -> ok end,
         application:stop(workerd_rpc)
     end,
     fun(Ctx) ->
         [
             {"Auto-discovered in workerd_native_bindings catalog", fun() -> test_catalog_discovery() end},
             {"Upsert, inspect, get, list, delete & HTTP endpoints", fun() -> test_crud_and_http(Ctx) end},
             {"Automatic fallback to workerd_rpc_registry routes", fun() -> test_route_registry_fallback(Ctx) end},
             {"Feature gating via BINDING_VERSION_METADATA_ENABLED=false", fun() -> test_feature_gating(Ctx) end}
         ]
     end}.

test_catalog_discovery() ->
    clear_env(),
    {ok, Entry} = workerd_native_bindings:get_binding(<<"version_metadata">>),
    ?assertEqual(<<"version_metadata">>, maps:get(<<"key">>, Entry)),
    ?assertEqual(true, maps:get(<<"implemented">>, Entry)),
    ?assertEqual(true, maps:get(<<"enabled">>, Entry)),
    ?assertEqual(<<"in_isolate">>, maps:get(<<"backend">>, Entry)),
    ?assertEqual(false, maps:get(<<"requires_downstream">>, Entry)),
    ?assertEqual(true, maps:get(<<"downstream_configured">>, Entry)),
    ?assertEqual(<<"bindings.version_metadata.enabled">>, maps:get(<<"helm_flag">>, Entry)).

test_crud_and_http(#{http_port := Port}) ->
    clear_env(),
    try ets:delete_all_objects(workerd_binding_version_metadata_tab) catch _:_ -> ok end,

    %% 1. Empty inspect returns in-isolate binding summary
    {200, SummaryResp} = http_json(post, Port, "/rpc/v1/native/version_metadata/inspect", <<"{}">>),
    ?assertEqual(true, maps:get(<<"ok">>, SummaryResp)),
    Summary = maps:get(<<"result">>, SummaryResp),
    ?assertEqual(<<"version_metadata">>, maps:get(<<"binding">>, Summary)),
    ?assertEqual(<<"in_isolate">>, maps:get(<<"mode">>, Summary)),
    ?assertEqual(false, maps:get(<<"requires_downstream">>, Summary)),
    ?assertEqual(true, maps:get(<<"downstream_configured">>, Summary)),

    %% 2. Inline payload inspect (id + tag + timestamp)
    {ok, InlineRes} = workerd_native_bindings:invoke(<<"version_metadata">>, <<"inspect">>, #{
        <<"id">> => <<"ver-inline-1">>,
        <<"tag">> => <<"beta-1">>,
        <<"timestamp">> => <<"2026-12-09T12:00:00Z">>
    }, #{}),
    ?assertEqual(<<"ver-inline-1">>, maps:get(<<"id">>, InlineRes)),
    ?assertEqual(<<"beta-1">>, maps:get(<<"tag">>, InlineRes)),
    ?assertEqual(<<"2026-12-09T12:00:00Z">>, maps:get(<<"timestamp">>, InlineRes)),
    ?assertEqual(<<"payload">>, maps:get(<<"source">>, InlineRes)),

    %% 3. Upsert worker version metadata via HTTP POST
    UpsertBody = workerd_rpc_config:json_encode(#{
        <<"worker">> => <<"edge-api">>,
        <<"namespace">> => <<"prod">>,
        <<"id">> => <<"9a8b7c6d-1234-4567-89ab-cdef01234567">>,
        <<"tag">> => <<"v2.4.0">>,
        <<"timestamp">> => <<"2026-12-09T20:15:00Z">>
    }),
    {200, UpsertResp} = http_json(post, Port, "/rpc/v1/native/version_metadata/upsert", UpsertBody),
    ?assertEqual(true, maps:get(<<"ok">>, UpsertResp)),
    Upserted = maps:get(<<"result">>, UpsertResp),
    ?assertEqual(<<"9a8b7c6d-1234-4567-89ab-cdef01234567">>, maps:get(<<"id">>, Upserted)),
    ?assertEqual(<<"v2.4.0">>, maps:get(<<"tag">>, Upserted)),
    ?assertEqual(<<"2026-12-09T20:15:00Z">>, maps:get(<<"timestamp">>, Upserted)),

    %% 4. Inspect via POST /rpc/v1/native/version_metadata/inspect and GET /inspect/:ns/:worker
    InspectBody = workerd_rpc_config:json_encode(#{<<"worker">> => <<"edge-api">>, <<"namespace">> => <<"prod">>}),
    {200, InspectResp} = http_json(post, Port, "/rpc/v1/native/version_metadata/inspect", InspectBody),
    Inspected = maps:get(<<"result">>, InspectResp),
    ?assertEqual(true, maps:get(<<"found">>, Inspected)),
    ?assertEqual(<<"9a8b7c6d-1234-4567-89ab-cdef01234567">>, maps:get(<<"id">>, Inspected)),
    ?assertEqual(<<"v2.4.0">>, maps:get(<<"tag">>, Inspected)),
    ?assertEqual(<<"metadata_store">>, maps:get(<<"source">>, Inspected)),

    {200, GetHttpResp} = http_json(get, Port, "/rpc/v1/native/version_metadata/inspect/prod/edge-api", <<>>),
    ?assertEqual(<<"v2.4.0">>, maps:get(<<"tag">>, maps:get(<<"result">>, GetHttpResp))),

    %% 5. Missing worker returns 404 not_found
    {404, MissingResp} = http_json(get, Port, "/rpc/v1/native/version_metadata/inspect/does-not-exist", <<>>),
    ?assertEqual(false, maps:get(<<"ok">>, MissingResp)),
    ?assertEqual(<<"not_found">>, maps:get(<<"code">>, maps:get(<<"error">>, MissingResp))),

    %% 6. Unsupported op returns 400 unsupported_op
    {400, BadOpResp} = http_json(post, Port, "/rpc/v1/native/version_metadata/bogus", <<"{}">>),
    ?assertEqual(false, maps:get(<<"ok">>, BadOpResp)),
    ?assertEqual(<<"unsupported_op">>, maps:get(<<"code">>, maps:get(<<"error">>, BadOpResp))),

    %% 7. Catalog stats report updated resource_count >= 1
    {ok, CatEntry} = workerd_native_bindings:get_binding(<<"version_metadata">>),
    ?assert(maps:get(<<"resource_count">>, CatEntry) >= 1),

    %% 8. Delete removes entry from metadata store
    {ok, DelRes} = workerd_native_bindings:invoke(<<"version_metadata">>, <<"delete">>, #{
        <<"worker">> => <<"edge-api">>,
        <<"namespace">> => <<"prod">>
    }, #{}),
    ?assertEqual(true, maps:get(<<"deleted">>, DelRes)),
    {error, <<"not_found">>, _} = workerd_native_bindings:invoke(<<"version_metadata">>, <<"get">>, #{
        <<"worker">> => <<"edge-api">>,
        <<"namespace">> => <<"prod">>
    }, #{}).

test_route_registry_fallback(#{http_port := Port}) ->
    clear_env(),
    {ok, _} = workerd_rpc_registry:route_upsert(#{
        <<"worker">> => <<"route-only-worker">>,
        <<"namespace">> => <<"default">>,
        <<"service_url">> => <<"http://worker-route-only-worker:8080">>,
        <<"version_id">> => <<"ver-from-route-99">>,
        <<"ready">> => true
    }),
    try
        {200, Resp} = http_json(get, Port, "/rpc/v1/native/version_metadata/inspect/route-only-worker", <<>>),
        ?assertEqual(true, maps:get(<<"ok">>, Resp)),
        Meta = maps:get(<<"result">>, Resp),
        ?assertEqual(true, maps:get(<<"found">>, Meta)),
        ?assertEqual(<<"ver-from-route-99">>, maps:get(<<"id">>, Meta)),
        ?assertEqual(<<>>, maps:get(<<"tag">>, Meta)),
        ?assertEqual(<<"route_registry">>, maps:get(<<"source">>, Meta)),
        Ts = maps:get(<<"timestamp">>, Meta),
        ?assert(is_binary(Ts) andalso byte_size(Ts) >= 20),

        %% List includes route-backed worker as well
        {200, ListResp} = http_json(get, Port, "/rpc/v1/native/version_metadata/list", <<>>),
        Versions = maps:get(<<"versions">>, maps:get(<<"result">>, ListResp)),
        ?assert(lists:any(fun(V) -> maps:get(<<"worker">>, V) =:= <<"route-only-worker">> end, Versions))
    after
        ok = workerd_rpc_registry:route_delete(<<"default">>, <<"route-only-worker">>)
    end.

test_feature_gating(#{http_port := Port}) ->
    clear_env(),
    true = os:putenv("BINDING_VERSION_METADATA_ENABLED", "false"),
    try
        ?assertEqual(false, workerd_native_bindings:is_enabled(<<"version_metadata">>)),
        {error, <<"binding_disabled">>, _} =
            workerd_native_bindings:invoke(<<"version_metadata">>, <<"inspect">>, #{}, #{}),
        {403, Resp} = http_json(post, Port, "/rpc/v1/native/version_metadata/inspect", <<"{}">>),
        ?assertEqual(false, maps:get(<<"ok">>, Resp)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, Resp)))
    after
        clear_env()
    end.

%%%===================================================================
%%% Test Helpers
%%%===================================================================

clear_env() ->
    os:unsetenv("BINDING_VERSION_METADATA_ENABLED"),
    os:unsetenv("BINDINGS_CONFIG_JSON"),
    ok.

http_json(Method, Port, Path, Body) ->
    {ok, _} = application:ensure_all_started(inets),
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    Req = case Method of
        get -> {Url, []};
        post -> {Url, [], "application/json", Body}
    end,
    {ok, {{_, Status, _}, _RespHdrs, RespBody}} =
        httpc:request(Method, Req, [{timeout, 5000}], [{body_format, binary}]),
    {ok, Decoded} = workerd_rpc_config:json_decode(RespBody),
    {Status, Decoded}.
