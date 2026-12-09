-module(workerd_binding_vectorize_tests).
-include_lib("eunit/include/eunit.hrl").

%%%===================================================================
%%% Vectorize Native Binding Plugin EUnit Suite
%%%   1. Auto-discovery, downstream metadata & 412 unconfigured guard
%%%   2. Real Qdrant REST API translation against local mock server
%%%   3. Real generic HTTP vector service translation (provider=http)
%%%   4. BINDINGS_CONFIG_JSON config fallback & 403 disabled gating
%%%===================================================================

vectorize_test_() ->
    {setup,
     fun() ->
         clear_env(),
         _ = application:load(workerd_rpc),
         application:set_env(workerd_rpc, tcp_port, 0),
         application:set_env(workerd_rpc, http_port, 0),
         application:set_env(workerd_rpc, auth_token, <<>>),
         {ok, _} = application:ensure_all_started(workerd_rpc),
         {workerd_rpc_tcp:port(), workerd_rpc_http:port()}
     end,
     fun(_Ports) ->
         clear_env(),
         application:stop(workerd_rpc)
     end,
     fun({TcpPort, HttpPort}) ->
         [
             {"Auto-discovery, downstream catalog flags, 412 unconfigured & 403 disabled",
              fun() -> test_autodiscovery_and_guards(TcpPort, HttpPort) end},
             {"Qdrant REST API full lifecycle against local mock Qdrant server",
              fun() -> test_qdrant_provider_e2e(HttpPort) end},
             {"Generic HTTP vector service provider (BINDING_VECTORIZE_PROVIDER=http)",
              fun() -> test_http_provider_e2e(HttpPort) end},
             {"BINDINGS_CONFIG_JSON fallback & unsupported provider error",
              fun() -> test_config_json_and_errors(HttpPort) end}
         ]
     end}.

%%%===================================================================
%%% 1. Auto-Discovery, Downstream Metadata & Guards
%%%===================================================================

test_autodiscovery_and_guards(TcpPort, HttpPort) ->
    clear_env(),
    try
        {ok, Entry} = workerd_native_bindings:get_binding(<<"vectorize">>),
        ?assertEqual(<<"vectorize">>, maps:get(<<"key">>, Entry)),
        ?assertEqual(<<"Vectorize">>, maps:get(<<"name">>, Entry)),
        ?assertEqual(true, maps:get(<<"implemented">>, Entry)),
        ?assertEqual(true, maps:get(<<"requires_downstream">>, Entry)),
        ?assertEqual(false, maps:get(<<"downstream_configured">>, Entry)),
        ?assertEqual(<<"qdrant">>, maps:get(<<"downstream_provider">>, Entry)),
        ?assertNotEqual(<<>>, maps:get(<<"downstream_hint">>, Entry)),

        %% Unconfigured HTTP calls MUST return 412 downstream_not_configured
        lists:foreach(
            fun({Op, Body}) ->
                {Status, Resp} = http_json(post, HttpPort, "/rpc/v1/native/vectorize/" ++ Op, Body),
                ?assertEqual(412, Status),
                ?assertEqual(false, maps:get(<<"ok">>, Resp)),
                Err = maps:get(<<"error">>, Resp),
                ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, Err)),
                ?assertNotEqual(nomatch, binary:match(maps:get(<<"message">>, Err), <<"BINDING_VECTORIZE_ENDPOINT">>))
            end,
            [
                {"describe", <<"{\"index_name\":\"docs\"}">>},
                {"insert", <<"{\"index_name\":\"docs\",\"vectors\":[{\"id\":\"1\",\"values\":[0.1,0.2]}]}">>},
                {"upsert", <<"{\"index_name\":\"docs\",\"vectors\":[{\"id\":\"1\",\"values\":[0.1,0.2]}]}">>},
                {"query", <<"{\"index_name\":\"docs\",\"vector\":[0.1,0.2]}">>},
                {"get_by_ids", <<"{\"index_name\":\"docs\",\"ids\":[\"1\"]}">>},
                {"delete_by_ids", <<"{\"index_name\":\"docs\",\"ids\":[\"1\"]}">>}
            ]
        ),

        %% Unconfigured TCP binding.native_call also returns downstream_not_configured
        TcpResp = tcp_rpc(TcpPort, <<"binding.native_call">>, #{
            <<"key">> => <<"vectorize">>,
            <<"op">> => <<"describe">>,
            <<"payload">> => #{<<"index_name">> => <<"docs">>}
        }),
        ?assertEqual(false, maps:get(<<"ok">>, TcpResp)),
        ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, TcpResp))),

        %% Disabled via BINDING_VECTORIZE_ENABLED=false returns HTTP 403 binding_disabled
        true = os:putenv("BINDING_VECTORIZE_ENABLED", "false"),
        {403, DisResp} = http_json(post, HttpPort, "/rpc/v1/native/vectorize/describe", <<"{\"index_name\":\"docs\"}">>),
        ?assertEqual(false, maps:get(<<"ok">>, DisResp)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, DisResp)))
    after
        clear_env()
    end.

%%%===================================================================
%%% 2. Qdrant REST API E2E Against Local Mock Qdrant Server
%%%===================================================================

test_qdrant_provider_e2e(HttpPort) ->
    clear_env(),
    {MockPort, MockPid, StoreTab, LogTab} = start_mock_qdrant_server(<<"qdrant-secret-key">>),
    try
        Endpoint = "http://127.0.0.1:" ++ integer_to_list(MockPort),
        true = os:putenv("BINDING_VECTORIZE_PROVIDER", "qdrant"),
        true = os:putenv("BINDING_VECTORIZE_ENDPOINT", Endpoint),
        true = os:putenv("BINDING_VECTORIZE_API_KEY", "qdrant-secret-key"),

        %% Live catalog reflects downstream_configured = true
        {ok, Entry} = workerd_native_bindings:get_binding(<<"vectorize">>),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, Entry)),
        ?assertEqual(<<"qdrant">>, maps:get(<<"downstream_provider">>, Entry)),

        %% 1. create_index -> PUT /collections/docs-idx
        {200, CreateRes} = native_post(HttpPort, "create_index", #{
            <<"index_name">> => <<"docs-idx">>,
            <<"dimensions">> => 3,
            <<"metric">> => <<"cosine">>
        }),
        ?assertEqual(true, maps:get(<<"ok">>, CreateRes)),
        ?assertEqual(<<"docs-idx">>, maps:get(<<"name">>, maps:get(<<"result">>, CreateRes))),
        ?assertEqual(3, maps:get(<<"dimensions">>, maps:get(<<"result">>, CreateRes))),

        %% 2. list_indexes -> GET /collections
        {200, ListRes} = native_post(HttpPort, "list_indexes", #{}),
        ?assertEqual([#{<<"name">> => <<"docs-idx">>}], maps:get(<<"indexes">>, maps:get(<<"result">>, ListRes))),

        %% 3. insert -> PUT /collections/docs-idx/points?wait=true
        {200, InsRes} = native_post(HttpPort, "insert", #{
            <<"index_name">> => <<"docs-idx">>,
            <<"vectors">> => [
                #{
                    <<"id">> => <<"v1">>,
                    <<"values">> => [1.0, 0.0, 0.0],
                    <<"namespace">> => <<"prod">>,
                    <<"metadata">> => #{<<"category">> => <<"docs">>, <<"rank">> => 10}
                },
                #{
                    <<"id">> => <<"v2">>,
                    <<"values">> => [0.0, 1.0, 0.0],
                    <<"namespace">> => <<"prod">>,
                    <<"metadata">> => #{<<"category">> => <<"blog">>, <<"rank">> => 5}
                }
            ]
        }),
        InsOut = maps:get(<<"result">>, InsRes),
        ?assertEqual(2, maps:get(<<"count">>, InsOut)),
        ?assertEqual([<<"v1">>, <<"v2">>], maps:get(<<"ids">>, InsOut)),
        ?assertNotEqual(<<>>, maps:get(<<"mutationId">>, InsOut)),

        %% 4. upsert -> updates v2 and inserts v3
        {200, UpRes} = native_post(HttpPort, "upsert", #{
            <<"index_name">> => <<"docs-idx">>,
            <<"vectors">> => [
                #{
                    <<"id">> => <<"v2">>,
                    <<"values">> => [0.8, 0.6, 0.0],
                    <<"namespace">> => <<"prod">>,
                    <<"metadata">> => #{<<"category">> => <<"docs">>, <<"rank">> => 20}
                },
                #{
                    <<"id">> => <<"v3">>,
                    <<"values">> => [0.0, 0.0, 1.0],
                    <<"namespace">> => <<"staging">>,
                    <<"metadata">> => #{<<"category">> => <<"docs">>, <<"rank">> => 1}
                }
            ]
        }),
        ?assertEqual(2, maps:get(<<"count">>, maps:get(<<"result">>, UpRes))),

        %% 5. describe -> GET /collections/docs-idx
        {200, DescRes} = native_post(HttpPort, "describe", #{<<"index_name">> => <<"docs-idx">>}),
        Desc = maps:get(<<"result">>, DescRes),
        ?assertEqual(<<"docs-idx">>, maps:get(<<"name">>, Desc)),
        ?assertEqual(3, maps:get(<<"dimensions">>, Desc)),
        ?assertEqual(3, maps:get(<<"vectorCount">>, Desc)),
        ?assertEqual(<<"cosine">>, maps:get(<<"metric">>, maps:get(<<"config">>, Desc))),

        %% 6. get_by_ids -> POST /collections/docs-idx/points
        {200, GetRes} = native_post(HttpPort, "get_by_ids", #{
            <<"index_name">> => <<"docs-idx">>,
            <<"ids">> => [<<"v1">>, <<"v2">>]
        }),
        Vecs = maps:get(<<"vectors">>, maps:get(<<"result">>, GetRes)),
        ?assertEqual(2, length(Vecs)),
        [FirstVec | _] = lists:sort(fun(A, B) -> maps:get(<<"id">>, A) =< maps:get(<<"id">>, B) end, Vecs),
        ?assertEqual(<<"v1">>, maps:get(<<"id">>, FirstVec)),
        ?assertEqual(<<"prod">>, maps:get(<<"namespace">>, FirstVec)),
        ?assertEqual(#{<<"category">> => <<"docs">>, <<"rank">> => 10}, maps:get(<<"metadata">>, FirstVec)),
        %% Internal __vectorize_namespace key must NOT leak into metadata
        ?assertEqual(false, maps:is_key(<<"__vectorize_namespace">>, maps:get(<<"metadata">>, FirstVec))),

        %% 7. query with namespace + metadata filter ($gte, $ne) + returnValues + returnMetadata
        {200, QueryRes} = native_post(HttpPort, "query", #{
            <<"index_name">> => <<"docs-idx">>,
            <<"vector">> => [1.0, 0.0, 0.0],
            <<"topK">> => 2,
            <<"namespace">> => <<"prod">>,
            <<"filter">> => #{
                <<"category">> => <<"docs">>,
                <<"rank">> => #{<<"$gte">> => 10, <<"$ne">> => 99}
            },
            <<"returnValues">> => true,
            <<"returnMetadata">> => <<"all">>
        }),
        QOut = maps:get(<<"result">>, QueryRes),
        ?assertEqual(2, maps:get(<<"count">>, QOut)),
        [TopMatch | _] = maps:get(<<"matches">>, QOut),
        ?assertEqual(<<"v1">>, maps:get(<<"id">>, TopMatch)),
        ?assert(maps:get(<<"score">>, TopMatch) > 0.99),
        ?assertEqual([1.0, 0.0, 0.0], maps:get(<<"values">>, TopMatch)),
        ?assertEqual(<<"prod">>, maps:get(<<"namespace">>, TopMatch)),
        ?assertEqual(<<"docs">>, maps:get(<<"category">>, maps:get(<<"metadata">>, TopMatch))),

        %% Verify the exact Qdrant search request captured by the mock server
        SearchLogs = [EntryLog || {_Seq, EntryLog} <- ets:tab2list(LogTab),
                                  maps:get(path, EntryLog) =:= <<"/collections/docs-idx/points/search">>],
        ?assert(length(SearchLogs) >= 1),
        LastSearch = lists:last(SearchLogs),
        ?assertEqual(<<"qdrant-secret-key">>, maps:get(<<"api-key">>, maps:get(headers, LastSearch))),
        SearchBody = maps:get(json, LastSearch),
        ?assertEqual(2, maps:get(<<"limit">>, SearchBody)),
        ?assertEqual(true, maps:get(<<"with_vector">>, SearchBody)),
        ?assertEqual(true, maps:get(<<"with_payload">>, SearchBody)),
        QFilter = maps:get(<<"filter">>, SearchBody),
        ?assert(length(maps:get(<<"must">>, QFilter)) >= 3),
        ?assertEqual(1, length(maps:get(<<"must_not">>, QFilter))),

        %% 8. query_by_id -> fetches point vector then searches
        {200, QByIdRes} = native_post(HttpPort, "query_by_id", #{
            <<"index_name">> => <<"docs-idx">>,
            <<"id">> => <<"v1">>,
            <<"topK">> => 2,
            <<"returnMetadata">> => <<"none">>
        }),
        QByIdMatches = maps:get(<<"matches">>, maps:get(<<"result">>, QByIdRes)),
        ?assert(length(QByIdMatches) >= 1),
        ?assertEqual(<<"v1">>, maps:get(<<"id">>, hd(QByIdMatches))),
        ?assertEqual(false, maps:is_key(<<"metadata">>, hd(QByIdMatches))),

        %% 9. metadata index create / list / delete
        {200, MetaCreate} = native_post(HttpPort, "create_metadata_index", #{
            <<"index_name">> => <<"docs-idx">>,
            <<"propertyName">> => <<"category">>,
            <<"type">> => <<"string">>
        }),
        ?assertEqual(<<"category">>, maps:get(<<"propertyName">>, maps:get(<<"result">>, MetaCreate))),

        {200, MetaList} = native_post(HttpPort, "list_metadata_indexes", #{<<"index_name">> => <<"docs-idx">>}),
        ?assertEqual(
            [#{<<"propertyName">> => <<"category">>, <<"indexType">> => <<"string">>}],
            maps:get(<<"metadataIndexes">>, maps:get(<<"result">>, MetaList))
        ),

        {200, MetaDel} = native_post(HttpPort, "delete_metadata_index", #{
            <<"index_name">> => <<"docs-idx">>,
            <<"propertyName">> => <<"category">>
        }),
        ?assertEqual(true, maps:get(<<"deleted">>, maps:get(<<"result">>, MetaDel))),

        %% 10. delete_by_ids -> POST /collections/docs-idx/points/delete?wait=true
        {200, DelRes} = native_post(HttpPort, "delete_by_ids", #{
            <<"index_name">> => <<"docs-idx">>,
            <<"ids">> => [<<"v3">>]
        }),
        ?assertEqual(1, maps:get(<<"count">>, maps:get(<<"result">>, DelRes))),

        {200, DescAfter} = native_post(HttpPort, "describe", #{<<"index_name">> => <<"docs-idx">>}),
        ?assertEqual(2, maps:get(<<"vectorCount">>, maps:get(<<"result">>, DescAfter))),

        %% 11. delete_index + 404 propagation
        {200, DelIdxRes} = native_post(HttpPort, "delete_index", #{<<"index_name">> => <<"docs-idx">>}),
        ?assertEqual(true, maps:get(<<"deleted">>, maps:get(<<"result">>, DelIdxRes))),

        {404, NotFoundRes} = native_post(HttpPort, "describe", #{<<"index_name">> => <<"missing-idx">>}),
        ?assertEqual(false, maps:get(<<"ok">>, NotFoundRes)),
        ?assertEqual(<<"not_found">>, maps:get(<<"code">>, maps:get(<<"error">>, NotFoundRes)))
    after
        stop_mock_server(MockPid, [StoreTab, LogTab]),
        clear_env()
    end.

%%%===================================================================
%%% 3. Generic HTTP Vector Service Provider (provider=http)
%%%===================================================================

test_http_provider_e2e(HttpPort) ->
    clear_env(),
    {MockPort, MockPid, LogTab} = start_mock_http_vector_server(<<"http-vec-token">>),
    try
        Endpoint = "http://127.0.0.1:" ++ integer_to_list(MockPort),
        true = os:putenv("BINDING_VECTORIZE_PROVIDER", "http"),
        true = os:putenv("BINDING_VECTORIZE_ENDPOINT", Endpoint),
        true = os:putenv("BINDING_VECTORIZE_API_KEY", "http-vec-token"),

        {ok, Entry} = workerd_native_bindings:get_binding(<<"vectorize">>),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, Entry)),
        ?assertEqual(<<"http">>, maps:get(<<"downstream_provider">>, Entry)),

        {200, DescRes} = native_post(HttpPort, "describe", #{<<"index_name">> => <<"embeddings">>}),
        ?assertEqual(<<"embeddings">>, maps:get(<<"name">>, maps:get(<<"result">>, DescRes))),
        ?assertEqual(768, maps:get(<<"dimensions">>, maps:get(<<"result">>, DescRes))),

        {200, InsRes} = native_post(HttpPort, "insert", #{
            <<"index_name">> => <<"embeddings">>,
            <<"vectors">> => [#{<<"id">> => <<"doc-1">>, <<"values">> => [0.5, 0.5]}]
        }),
        ?assertEqual(1, maps:get(<<"count">>, maps:get(<<"result">>, InsRes))),

        {200, QRes} = native_post(HttpPort, "query", #{
            <<"index_name">> => <<"embeddings">>,
            <<"vector">> => [0.5, 0.5],
            <<"topK">> => 3
        }),
        ?assertEqual(1, maps:get(<<"count">>, maps:get(<<"result">>, QRes))),

        {200, GetRes} = native_post(HttpPort, "get_by_ids", #{
            <<"index_name">> => <<"embeddings">>,
            <<"ids">> => [<<"doc-1">>]
        }),
        ?assertEqual(1, length(maps:get(<<"vectors">>, maps:get(<<"result">>, GetRes)))),

        {200, DelRes} = native_post(HttpPort, "delete_by_ids", #{
            <<"index_name">> => <<"embeddings">>,
            <<"ids">> => [<<"doc-1">>]
        }),
        ?assertEqual(1, maps:get(<<"count">>, maps:get(<<"result">>, DelRes))),

        %% Verify Bearer + X-API-Key auth headers were sent on every request
        Logs = [L || {_Seq, L} <- ets:tab2list(LogTab)],
        ?assertEqual(5, length(Logs)),
        lists:foreach(
            fun(L) ->
                Hdrs = maps:get(headers, L),
                ?assertEqual(<<"Bearer http-vec-token">>, maps:get(<<"authorization">>, Hdrs)),
                ?assertEqual(<<"http-vec-token">>, maps:get(<<"x-api-key">>, Hdrs))
            end,
            Logs
        )
    after
        stop_mock_server(MockPid, [LogTab]),
        clear_env()
    end.

%%%===================================================================
%%% 4. BINDINGS_CONFIG_JSON Fallback & Error Handling
%%%===================================================================

test_config_json_and_errors(HttpPort) ->
    clear_env(),
    {MockPort, MockPid, LogTab} = start_mock_http_vector_server(<<"cfg-json-key">>),
    try
        Endpoint = list_to_binary("http://127.0.0.1:" ++ integer_to_list(MockPort)),
        CfgJson = workerd_rpc_config:json_encode(#{
            <<"vectorize">> => #{
                <<"enabled">> => true,
                <<"provider">> => <<"http">>,
                <<"endpoint">> => Endpoint,
                <<"apiKey">> => <<"cfg-json-key">>
            }
        }),
        true = os:putenv("BINDINGS_CONFIG_JSON", binary_to_list(CfgJson)),

        {200, DescRes} = native_post(HttpPort, "describe", #{<<"index_name">> => <<"cfg-idx">>}),
        ?assertEqual(<<"cfg-idx">>, maps:get(<<"name">>, maps:get(<<"result">>, DescRes))),

        %% Unsupported provider returns 400 unsupported_provider
        true = os:putenv("BINDING_VECTORIZE_PROVIDER", "unknown_db"),
        {400, BadProv} = native_post(HttpPort, "describe", #{<<"index_name">> => <<"cfg-idx">>}),
        ?assertEqual(false, maps:get(<<"ok">>, BadProv)),
        ?assertEqual(<<"unsupported_provider">>, maps:get(<<"code">>, maps:get(<<"error">>, BadProv)))
    after
        stop_mock_server(MockPid, [LogTab]),
        clear_env()
    end.

%%%===================================================================
%%% Local Mock Qdrant REST Server
%%%===================================================================

start_mock_qdrant_server(ExpectedApiKey) ->
    StoreTab = ets:new(mock_qdrant_store, [set, public]),
    LogTab = ets:new(mock_qdrant_log, [ordered_set, public]),
    {ok, LSock} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(LSock),
    Pid = spawn(fun() ->
        mock_accept_loop(LSock, fun(Req) ->
            handle_mock_qdrant(Req, ExpectedApiKey, StoreTab, LogTab)
        end)
    end),
    {Port, Pid, StoreTab, LogTab}.

handle_mock_qdrant(#{method := Method, path := Path, headers := Headers, body := Body}, ExpectedApiKey, StoreTab, LogTab) ->
    Decoded = case Body of
        <<>> -> #{};
        _ ->
            case workerd_rpc_config:json_decode(Body) of
                {ok, M} -> M;
                _ -> #{}
            end
    end,
    Seq = erlang:unique_integer([positive, monotonic]),
    ets:insert(LogTab, {Seq, #{method => Method, path => Path, headers => Headers, json => Decoded}}),
    case maps:get(<<"api-key">>, Headers, <<>>) of
        ExpectedApiKey ->
            route_mock_qdrant(Method, Path, Decoded, StoreTab);
        _ ->
            {401, #{<<"status">> => #{<<"error">> => <<"Unauthorized: invalid api-key">>}}}
    end.

route_mock_qdrant(<<"GET">>, <<"/collections">>, _Body, StoreTab) ->
    Cols = [
        #{<<"name">> => Name}
        || {{collection, Name}, _Meta} <- ets:tab2list(StoreTab)
    ],
    {200, #{<<"status">> => <<"ok">>, <<"result">> => #{<<"collections">> => Cols}}};

route_mock_qdrant(Method, Path, Body, StoreTab) ->
    CleanPath = hd(binary:split(Path, <<"?">>)),
    Segs = [S || S <- binary:split(CleanPath, <<"/">>, [global]), S =/= <<>>],
    case {Method, Segs} of
        {<<"PUT">>, [<<"collections">>, Col]} ->
            VecCfg = maps:get(<<"vectors">>, Body, #{<<"size">> => 768, <<"distance">> => <<"Cosine">>}),
            ets:insert(StoreTab, {{collection, Col}, #{vectors => VecCfg, schema => #{}}}),
            {200, #{<<"status">> => <<"ok">>, <<"result">> => true}};

        {<<"DELETE">>, [<<"collections">>, Col]} ->
            ets:delete(StoreTab, {collection, Col}),
            {200, #{<<"status">> => <<"ok">>, <<"result">> => true}};

        {<<"GET">>, [<<"collections">>, Col]} ->
            case ets:lookup(StoreTab, {collection, Col}) of
                [] ->
                    {404, #{<<"status">> => #{<<"error">> => <<"Collection not found">>}}};
                [{_, #{vectors := VecCfg, schema := Schema}}] ->
                    PointsCount = length([1 || {{point, C, _}, _} <- ets:tab2list(StoreTab), C =:= Col]),
                    {200, #{
                        <<"status">> => <<"ok">>,
                        <<"result">> => #{
                            <<"status">> => <<"green">>,
                            <<"points_count">> => PointsCount,
                            <<"vectors_count">> => PointsCount,
                            <<"config">> => #{<<"params">> => #{<<"vectors">> => VecCfg}},
                            <<"payload_schema">> => Schema
                        }
                    }}
            end;

        {<<"PUT">>, [<<"collections">>, Col, <<"points">>]} ->
            Points = maps:get(<<"points">>, Body, []),
            lists:foreach(
                fun(P) ->
                    Id = workerd_rpc_config:to_binary(maps:get(<<"id">>, P)),
                    ets:insert(StoreTab, {{point, Col, Id}, P})
                end,
                Points
            ),
            {200, #{<<"status">> => <<"ok">>, <<"result">> => #{<<"operation_id">> => 101, <<"status">> => <<"completed">>}}};

        {<<"POST">>, [<<"collections">>, Col, <<"points">>]} ->
            Ids = [workerd_rpc_config:to_binary(I) || I <- maps:get(<<"ids">>, Body, [])],
            Found = lists:filtermap(
                fun(Id) ->
                    case ets:lookup(StoreTab, {point, Col, Id}) of
                        [{_, P}] -> {true, P};
                        [] -> false
                    end
                end,
                Ids
            ),
            {200, #{<<"status">> => <<"ok">>, <<"result">> => Found}};

        {<<"POST">>, [<<"collections">>, Col, <<"points">>, <<"search">>]} ->
            QVec = maps:get(<<"vector">>, Body, []),
            Limit = maps:get(<<"limit">>, Body, 5),
            Filter = maps:get(<<"filter">>, Body, undefined),
            AllPoints = [P || {{point, C, _}, P} <- ets:tab2list(StoreTab), C =:= Col],
            Filtered = [P || P <- AllPoints, mock_filter_match(P, Filter)],
            Scored = lists:sort(
                fun(A, B) -> maps:get(<<"score">>, A) >= maps:get(<<"score">>, B) end,
                [
                    P#{<<"score">> => cosine_sim(QVec, maps:get(<<"vector">>, P, []))}
                    || P <- Filtered
                ]
            ),
            {200, #{<<"status">> => <<"ok">>, <<"result">> => lists:sublist(Scored, Limit)}};

        {<<"POST">>, [<<"collections">>, Col, <<"points">>, <<"delete">>]} ->
            Ids = [workerd_rpc_config:to_binary(I) || I <- maps:get(<<"points">>, Body, [])],
            lists:foreach(fun(Id) -> ets:delete(StoreTab, {point, Col, Id}) end, Ids),
            {200, #{<<"status">> => <<"ok">>, <<"result">> => #{<<"operation_id">> => 102, <<"status">> => <<"completed">>}}};

        {<<"PUT">>, [<<"collections">>, Col, <<"index">>]} ->
            FieldName = maps:get(<<"field_name">>, Body),
            FieldSchema = maps:get(<<"field_schema">>, Body, <<"keyword">>),
            case ets:lookup(StoreTab, {collection, Col}) of
                [{_, #{schema := Schema} = Meta}] ->
                    Schema1 = Schema#{FieldName => #{<<"data_type">> => FieldSchema}},
                    ets:insert(StoreTab, {{collection, Col}, Meta#{schema => Schema1}}),
                    {200, #{<<"status">> => <<"ok">>, <<"result">> => #{<<"operation_id">> => 103}}};
                [] ->
                    {404, #{<<"status">> => #{<<"error">> => <<"Collection not found">>}}}
            end;

        {<<"DELETE">>, [<<"collections">>, Col, <<"index">>, FieldName]} ->
            case ets:lookup(StoreTab, {collection, Col}) of
                [{_, #{schema := Schema} = Meta}] ->
                    Schema1 = maps:remove(FieldName, Schema),
                    ets:insert(StoreTab, {{collection, Col}, Meta#{schema => Schema1}}),
                    {200, #{<<"status">> => <<"ok">>, <<"result">> => #{<<"operation_id">> => 104}}};
                [] ->
                    {404, #{<<"status">> => #{<<"error">> => <<"Collection not found">>}}}
            end;

        _ ->
            {404, #{<<"status">> => #{<<"error">> => <<"Mock Qdrant route not found">>}}}
    end.

mock_filter_match(_Point, undefined) ->
    true;
mock_filter_match(Point, Filter) when is_map(Filter) ->
    Payload = maps:get(<<"payload">>, Point, #{}),
    Must = maps:get(<<"must">>, Filter, []),
    MustNot = maps:get(<<"must_not">>, Filter, []),
    lists:all(fun(C) -> mock_cond_match(Payload, C) end, Must) andalso
        not lists:any(fun(C) -> mock_cond_match(Payload, C) end, MustNot).

mock_cond_match(Payload, #{<<"key">> := K, <<"match">> := #{<<"value">> := V}}) ->
    maps:get(K, Payload, undefined) =:= V;
mock_cond_match(Payload, #{<<"key">> := K, <<"match">> := #{<<"any">> := List}}) ->
    lists:member(maps:get(K, Payload, undefined), List);
mock_cond_match(Payload, #{<<"key">> := K, <<"range">> := Range}) ->
    case maps:get(K, Payload, undefined) of
        Val when is_number(Val) ->
            check_range(Val, Range);
        _ ->
            false
    end;
mock_cond_match(_, _) ->
    true.

check_range(Val, Range) ->
    maps:fold(
        fun
            (<<"gte">>, R, Acc) -> Acc andalso Val >= R;
            (<<"gt">>, R, Acc) -> Acc andalso Val > R;
            (<<"lte">>, R, Acc) -> Acc andalso Val =< R;
            (<<"lt">>, R, Acc) -> Acc andalso Val < R;
            (_, _, Acc) -> Acc
        end,
        true,
        Range
    ).

cosine_sim(A, B) when length(A) =:= length(B), length(A) > 0 ->
    Dot = lists:sum([X * Y || {X, Y} <- lists:zip(A, B)]),
    MagA = math:sqrt(lists:sum([X * X || X <- A])),
    MagB = math:sqrt(lists:sum([Y * Y || Y <- B])),
    case MagA * MagB of
        Z when Z == 0 -> 0.0;
        Denom -> Dot / Denom
    end;
cosine_sim(_, _) ->
    0.0.

%%%===================================================================
%%% Local Mock Generic HTTP Vector Service
%%%===================================================================

start_mock_http_vector_server(ExpectedToken) ->
    LogTab = ets:new(mock_http_vec_log, [ordered_set, public]),
    {ok, LSock} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(LSock),
    Pid = spawn(fun() ->
        mock_accept_loop(LSock, fun(Req) ->
            handle_mock_http_vector(Req, ExpectedToken, LogTab)
        end)
    end),
    {Port, Pid, LogTab}.

handle_mock_http_vector(#{method := Method, path := Path, headers := Headers, body := Body}, ExpectedToken, LogTab) ->
    Decoded = case Body of
        <<>> -> #{};
        _ ->
            case workerd_rpc_config:json_decode(Body) of
                {ok, M} -> M;
                _ -> #{}
            end
    end,
    Seq = erlang:unique_integer([positive, monotonic]),
    ets:insert(LogTab, {Seq, #{method => Method, path => Path, headers => Headers, json => Decoded}}),
    ExpectedAuth = <<"Bearer ", ExpectedToken/binary>>,
    case maps:get(<<"authorization">>, Headers, <<>>) of
        ExpectedAuth ->
            Segs = [S || S <- binary:split(Path, <<"/">>, [global]), S =/= <<>>],
            case {Method, Segs} of
                {<<"GET">>, [<<"indexes">>, Idx]} ->
                    {200, #{<<"name">> => Idx, <<"dimensions">> => 768, <<"vectorCount">> => 1}};
                {<<"POST">>, [<<"indexes">>, _Idx, <<"insert">>]} ->
                    Vecs = maps:get(<<"vectors">>, Decoded, []),
                    {200, #{<<"mutationId">> => <<"http-mut-1">>, <<"count">> => length(Vecs)}};
                {<<"POST">>, [<<"indexes">>, _Idx, <<"query">>]} ->
                    {200, #{<<"count">> => 1, <<"matches">> => [#{<<"id">> => <<"doc-1">>, <<"score">> => 0.99}]}};
                {<<"POST">>, [<<"indexes">>, _Idx, <<"get_by_ids">>]} ->
                    {200, [#{<<"id">> => <<"doc-1">>, <<"values">> => [0.5, 0.5]}]};
                {<<"POST">>, [<<"indexes">>, _Idx, <<"delete_by_ids">>]} ->
                    Ids = maps:get(<<"ids">>, Decoded, []),
                    {200, #{<<"mutationId">> => <<"http-mut-2">>, <<"count">> => length(Ids)}};
                _ ->
                    {404, #{<<"error">> => <<"not found">>}}
            end;
        _ ->
            {401, #{<<"error">> => <<"unauthorized">>}}
    end.

%%%===================================================================
%%% Minimal Local HTTP/1.1 Mock Server Plumbing
%%%===================================================================

mock_accept_loop(LSock, Handler) ->
    case gen_tcp:accept(LSock) of
        {ok, Sock} ->
            spawn(fun() -> mock_handle_conn(Sock, Handler) end),
            mock_accept_loop(LSock, Handler);
        {error, closed} ->
            ok;
        {error, _} ->
            ok
    end.

mock_handle_conn(Sock, Handler) ->
    case read_mock_req(Sock, <<>>) of
        {ok, Req} ->
            {Status, RespTerm} = Handler(Req),
            RespBody = workerd_rpc_config:json_encode(RespTerm),
            Resp = [
                "HTTP/1.1 ", integer_to_list(Status), " OK\r\n",
                "Content-Type: application/json\r\n",
                "Content-Length: ", integer_to_list(byte_size(RespBody)), "\r\n",
                "Connection: close\r\n\r\n",
                RespBody
            ],
            _ = gen_tcp:send(Sock, Resp),
            gen_tcp:close(Sock);
        _ ->
            gen_tcp:close(Sock)
    end.

read_mock_req(Sock, Acc) ->
    case binary:split(Acc, <<"\r\n\r\n">>) of
        [Head, Rest] ->
            [ReqLine | HdrLines] = binary:split(Head, <<"\r\n">>, [global]),
            [Method, Path | _] = binary:split(ReqLine, <<" ">>, [global]),
            Headers = lists:foldl(
                fun(Line, HAcc) ->
                    case binary:split(Line, <<":">>) of
                        [K, V] ->
                            HAcc#{string:lowercase(string:trim(K)) => string:trim(V)};
                        _ ->
                            HAcc
                    end
                end,
                #{},
                HdrLines
            ),
            CLen = workerd_rpc_config:to_integer(maps:get(<<"content-length">>, Headers, <<"0">>), 0),
            Body = read_exact(Sock, Rest, CLen),
            {ok, #{method => Method, path => Path, headers => Headers, body => Body}};
        _ ->
            case gen_tcp:recv(Sock, 0, 5000) of
                {ok, Chunk} -> read_mock_req(Sock, <<Acc/binary, Chunk/binary>>);
                Err -> Err
            end
    end.

read_exact(_Sock, Buf, Len) when byte_size(Buf) >= Len ->
    binary:part(Buf, 0, Len);
read_exact(Sock, Buf, Len) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Chunk} -> read_exact(Sock, <<Buf/binary, Chunk/binary>>, Len);
        _ -> Buf
    end.

stop_mock_server(Pid, Tabs) ->
    try exit(Pid, kill) catch _:_ -> ok end,
    lists:foreach(fun(T) -> try ets:delete(T) catch _:_ -> ok end end, Tabs),
    ok.

%%%===================================================================
%%% RPC & Env Test Helpers
%%%===================================================================

clear_env() ->
    _ = os:unsetenv("BINDING_VECTORIZE_ENDPOINT"),
    _ = os:unsetenv("BINDING_VECTORIZE_API_KEY"),
    _ = os:unsetenv("BINDING_VECTORIZE_PROVIDER"),
    _ = os:unsetenv("BINDING_VECTORIZE_ENABLED"),
    _ = os:unsetenv("BINDINGS_CONFIG_JSON"),
    ok.

native_post(HttpPort, Op, PayloadMap) ->
    http_json(post, HttpPort, "/rpc/v1/native/vectorize/" ++ Op, workerd_rpc_config:json_encode(PayloadMap)).

http_json(Method, Port, Path, Body) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    Req = case Method of
        get -> {Url, []};
        _ -> {Url, [], "application/json", Body}
    end,
    {ok, {{_, Status, _}, _, RespBody}} =
        httpc:request(Method, Req, [{timeout, 5000}], [{body_format, binary}]),
    {ok, Decoded} = workerd_rpc_config:json_decode(RespBody),
    {Status, Decoded}.

tcp_rpc(Port, Method, Params) ->
    {ok, Sock} = gen_tcp:connect("127.0.0.1", Port, [binary, {packet, 4}, {active, false}], 3000),
    try
        Req = workerd_rpc_config:json_encode(#{
            <<"id">> => <<"vec-test">>,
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
