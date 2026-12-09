-module(workerd_binding_ai_search_tests).
-include_lib("eunit/include/eunit.hrl").

%%%===================================================================
%%% EUnit Suite for workerd_binding_ai_search
%%%===================================================================

ai_search_test_() ->
    {setup,
     fun() ->
         clear_env(),
         _ = application:load(workerd_rpc),
         application:set_env(workerd_rpc, tcp_port, 0),
         application:set_env(workerd_rpc, http_port, 0),
         application:set_env(workerd_rpc, auth_token, <<>>),
         application:set_env(workerd_rpc, federation_peers, []),
         {ok, _} = application:ensure_all_started(workerd_rpc),
         #{
             http_port => workerd_rpc_http:port(),
             tcp_port => workerd_rpc_tcp:port()
         }
     end,
     fun(_Ctx) ->
         clear_env(),
         application:stop(workerd_rpc)
     end,
     fun(Ctx) ->
         [
             {"Auto-discovery, catalog metadata & 412 downstream_not_configured guard",
              fun() -> test_autodiscovery_and_unconfigured_guard(Ctx) end},
             {"Feature toggle 403 binding_disabled enforcement",
              fun() -> test_disabled_toggle(Ctx) end},
             {"Generic HTTP provider end-to-end (search, ai_search, chat_completions, CRUD, auth)",
              fun() -> test_http_provider_e2e(Ctx) end},
             {"Meilisearch provider end-to-end + optional LLM RAG synthesis",
              fun() -> test_meilisearch_provider_and_llm_e2e(Ctx) end},
             {"Qdrant provider end-to-end (text query, vector search, CRUD, extractive RAG)",
              fun() -> test_qdrant_provider_e2e(Ctx) end},
             {"BINDINGS_CONFIG_JSON config resolution & error handling",
              fun() -> test_json_config_and_errors(Ctx) end}
         ]
     end}.

%%%===================================================================
%%% 1. Auto-discovery & 412 downstream_not_configured
%%%===================================================================

test_autodiscovery_and_unconfigured_guard(#{http_port := Port}) ->
    clear_env(),
    try
        {ok, Entry} = workerd_native_bindings:get_binding(<<"ai_search">>),
        ?assertEqual(<<"ai_search">>, maps:get(<<"key">>, Entry)),
        ?assertEqual(true, maps:get(<<"implemented">>, Entry)),
        ?assertEqual(true, maps:get(<<"requires_downstream">>, Entry)),
        ?assertEqual(false, maps:get(<<"downstream_configured">>, Entry)),
        ?assertEqual(<<"qdrant">>, maps:get(<<"downstream_provider">>, Entry)),
        ?assertNotEqual(<<>>, maps:get(<<"downstream_hint">>, Entry)),
        ?assertEqual([<<"ai_search">>, <<"ai_search_namespace">>], maps:get(<<"wrangler_types">>, Entry)),

        %% Lookup by wrangler type alias also resolves to ai_search
        {ok, NsEntry} = workerd_native_bindings:get_binding(<<"ai_search_namespace">>),
        ?assertEqual(<<"ai_search">>, maps:get(<<"key">>, NsEntry)),

        %% Direct invoke returns downstream_not_configured
        {error, <<"downstream_not_configured">>, Hint} =
            workerd_native_bindings:invoke(<<"ai_search">>, <<"search">>, #{<<"query">> => <<"hello">>}, #{}),
        ?assertNotEqual(nomatch, binary:match(Hint, <<"BINDING_AI_SEARCH_ENDPOINT">>)),

        %% HTTP endpoints return 412 Precondition Failed when unconfigured
        lists:foreach(
            fun(Op) ->
                {412, Body} = http_json(post, Port, "/rpc/v1/native/ai_search/" ++ Op, #{<<"query">> => <<"hello">>}),
                ?assertEqual(false, maps:get(<<"ok">>, Body)),
                ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, Body)))
            end,
            ["search", "ai_search", "chat_completions", "list_instances"]
        )
    after
        clear_env()
    end.

%%%===================================================================
%%% 2. Feature Toggle Gating (403 binding_disabled)
%%%===================================================================

test_disabled_toggle(#{http_port := Port}) ->
    clear_env(),
    try
        true = os:putenv("BINDING_AI_SEARCH_ENABLED", "false"),
        {403, Body} = http_json(post, Port, "/rpc/v1/native/ai_search/search", #{<<"query">> => <<"test">>}),
        ?assertEqual(false, maps:get(<<"ok">>, Body)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, Body)))
    after
        clear_env()
    end.

%%%===================================================================
%%% 3. Generic HTTP Provider E2E
%%%===================================================================

test_http_provider_e2e(#{http_port := Port}) ->
    clear_env(),
    Self = self(),
    {MockPid, MockPort} = start_mock_http(fun(Method, Path, Hdrs, Body) ->
        Self ! {mock_req, Method, Path, Hdrs, Body},
        case {Method, Path} of
            {<<"POST">>, <<"/search">>} ->
                {200, #{
                    <<"search_query">> => <<"cloudflare workers">>,
                    <<"has_more">> => false,
                    <<"next_page">> => null,
                    <<"data">> => [
                        #{
                            <<"file_id">> => <<"f-1">>,
                            <<"filename">> => <<"workers.md">>,
                            <<"score">> => 0.94,
                            <<"attributes">> => #{<<"folder">> => <<"docs/">>},
                            <<"content">> => [#{<<"id">> => <<"c-1">>, <<"type">> => <<"text">>, <<"text">> => <<"Workers run at the edge.">>}]
                        }
                    ]
                }};
            {<<"POST">>, <<"/ai-search">>} ->
                {200, #{
                    <<"response">> => <<"Cloudflare Workers execute JavaScript at the global edge.">>,
                    <<"search_query">> => <<"what are workers">>,
                    <<"model">> => <<"@cf/meta/llama-3.1-8b-instruct">>,
                    <<"data">> => [
                        #{<<"file_id">> => <<"f-1">>, <<"filename">> => <<"workers.md">>, <<"score">> => 0.95, <<"text">> => <<"Workers run at the edge.">>}
                    ]
                }};
            {<<"POST">>, <<"/chat/completions">>} ->
                {200, #{
                    <<"choices">> => [
                        #{<<"message">> => #{<<"role">> => <<"assistant">>, <<"content">> => <<"Edge compute answer.">>}}
                    ],
                    <<"model">> => <<"gpt-4o-mini">>,
                    <<"data">> => [
                        #{<<"id">> => <<"f-2">>, <<"filename">> => <<"edge.md">>, <<"score">> => 0.88, <<"text">> => <<"Edge compute.">>}
                    ]
                }};
            {<<"POST">>, <<"/documents">>} ->
                {200, #{<<"indexed">> => true, <<"id">> => <<"doc-42">>}};
            {<<"DELETE">>, <<"/documents/doc-42?instance=docs-rag">>} ->
                {200, #{<<"deleted">> => true}};
            {<<"GET">>, <<"/instances">>} ->
                {200, #{<<"instances">> => [#{<<"name">> => <<"docs-rag">>}, #{<<"name">> => <<"support-kb">>}]}};
            _ ->
                {404, #{<<"error">> => <<"not found">>}}
        end
    end),
    try
        Endpoint = lists:flatten(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        true = os:putenv("BINDING_AI_SEARCH_ENDPOINT", Endpoint),
        true = os:putenv("BINDING_AI_SEARCH_API_KEY", "secret-search-key"),
        true = os:putenv("BINDING_AI_SEARCH_PROVIDER", "http"),

        %% Live catalog reports downstream_configured = true
        {ok, Entry} = workerd_native_bindings:get_binding(<<"ai_search">>),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, Entry)),
        ?assertEqual(<<"http">>, maps:get(<<"downstream_provider">>, Entry)),

        %% 1) search
        {200, SearchResp} = http_json(post, Port, "/rpc/v1/native/ai_search/search", #{
            <<"instance">> => <<"docs-rag">>,
            <<"query">> => <<"cloudflare workers">>,
            <<"max_num_results">> => 5
        }),
        ?assertEqual(true, maps:get(<<"ok">>, SearchResp)),
        SRes = maps:get(<<"result">>, SearchResp),
        ?assertEqual(<<"cloudflare workers">>, maps:get(<<"search_query">>, SRes)),
        [Doc1] = maps:get(<<"data">>, SRes),
        ?assertEqual(<<"f-1">>, maps:get(<<"file_id">>, Doc1)),
        ?assertEqual(<<"workers.md">>, maps:get(<<"filename">>, Doc1)),
        ?assertEqual(0.94, maps:get(<<"score">>, Doc1)),

        %% Verify auth & instance headers reached downstream
        receive
            {mock_req, <<"POST">>, <<"/search">>, RecvHdrs, RecvBody} ->
                ?assertEqual(<<"Bearer secret-search-key">>, maps:get(<<"authorization">>, RecvHdrs)),
                ?assertEqual(<<"secret-search-key">>, maps:get(<<"x-api-key">>, RecvHdrs)),
                ?assertEqual(<<"docs-rag">>, maps:get(<<"x-ai-search-instance">>, RecvHdrs)),
                {ok, SentJson} = workerd_rpc_config:json_decode(RecvBody),
                ?assertEqual(5, maps:get(<<"max_num_results">>, SentJson))
        after 2000 ->
            error(missing_mock_search_request)
        end,

        %% 2) ai_search (AutoRAG)
        {200, RagResp} = http_json(post, Port, "/rpc/v1/native/ai_search/ai_search", #{
            <<"instance">> => <<"docs-rag">>,
            <<"query">> => <<"what are workers">>
        }),
        ?assertEqual(true, maps:get(<<"ok">>, RagResp)),
        RagRes = maps:get(<<"result">>, RagResp),
        ?assertEqual(<<"Cloudflare Workers execute JavaScript at the global edge.">>, maps:get(<<"response">>, RagRes)),
        ?assertEqual(1, length(maps:get(<<"data">>, RagRes))),
        drain_mock(),

        %% 3) chat_completions (OpenAI choices format normalized)
        {200, ChatResp} = http_json(post, Port, "/rpc/v1/native/ai_search/chat_completions", #{
            <<"instance">> => <<"docs-rag">>,
            <<"messages">> => [#{<<"role">> => <<"user">>, <<"content">> => <<"Explain edge compute">>}]
        }),
        ChatRes = maps:get(<<"result">>, ChatResp),
        ?assertEqual(<<"Edge compute answer.">>, maps:get(<<"response">>, ChatRes)),
        ?assertEqual(<<"gpt-4o-mini">>, maps:get(<<"model">>, ChatRes)),
        drain_mock(),

        %% 4) index_document, delete_document, list_instances
        {200, IdxResp} = http_json(post, Port, "/rpc/v1/native/ai_search/index_document", #{
            <<"instance">> => <<"docs-rag">>,
            <<"id">> => <<"doc-42">>,
            <<"text">> => <<"Indexed document">>
        }),
        ?assertEqual(true, maps:get(<<"indexed">>, maps:get(<<"result">>, IdxResp))),
        drain_mock(),

        {200, DelResp} = http_json(post, Port, "/rpc/v1/native/ai_search/delete_document", #{
            <<"instance">> => <<"docs-rag">>,
            <<"id">> => <<"doc-42">>
        }),
        ?assertEqual(true, maps:get(<<"deleted">>, maps:get(<<"result">>, DelResp))),
        drain_mock(),

        {200, ListResp} = http_json(post, Port, "/rpc/v1/native/ai_search/list_instances", #{}),
        ?assertEqual(2, length(maps:get(<<"instances">>, maps:get(<<"result">>, ListResp)))),
        drain_mock()
    after
        stop_mock_http(MockPid),
        clear_env()
    end.

%%%===================================================================
%%% 4. Meilisearch Provider + Optional LLM Synthesis E2E
%%%===================================================================

test_meilisearch_provider_and_llm_e2e(#{http_port := Port}) ->
    clear_env(),
    Self = self(),
    {MeiliPid, MeiliPort} = start_mock_http(fun(Method, Path, Hdrs, Body) ->
        Self ! {meili_req, Method, Path, Hdrs, Body},
        case {Method, Path} of
            {<<"POST">>, <<"/indexes/docs-idx/search">>} ->
                {200, #{
                    <<"query">> => <<"durable objects">>,
                    <<"estimatedTotalHits">> => 5,
                    <<"offset">> => 0,
                    <<"hits">> => [
                        #{
                            <<"id">> => <<"do-1">>,
                            <<"filename">> => <<"durable-objects.md">>,
                            <<"text">> => <<"Durable Objects provide strongly consistent coordination.">>,
                            <<"_rankingScore">> => 0.91,
                            <<"category">> => <<"storage">>
                        }
                    ]
                }};
            {<<"POST">>, <<"/indexes/docs-idx/documents">>} ->
                {202, #{<<"taskUid">> => 101, <<"status">> => <<"enqueued">>}};
            {<<"DELETE">>, <<"/indexes/docs-idx/documents/do-1">>} ->
                {202, #{<<"taskUid">> => 102, <<"status">> => <<"enqueued">>}};
            {<<"GET">>, <<"/indexes">>} ->
                {200, #{<<"results">> => [#{<<"uid">> => <<"docs-idx">>}]}};
            _ ->
                {404, #{<<"message">> => <<"not found">>}}
        end
    end),
    {LlmPid, LlmPort} = start_mock_http(fun(Method, Path, Hdrs, Body) ->
        Self ! {llm_req, Method, Path, Hdrs, Body},
        case {Method, Path} of
            {<<"POST">>, <<"/chat/completions">>} ->
                {200, #{
                    <<"model">> => <<"gpt-4o-mini">>,
                    <<"choices">> => [
                        #{<<"message">> => #{<<"role">> => <<"assistant">>, <<"content">> => <<"Synthesized: Durable Objects coordinate state.">>}}
                    ]
                }};
            _ ->
                {404, #{}}
        end
    end),
    try
        true = os:putenv("BINDING_AI_SEARCH_ENDPOINT", lists:flatten(io_lib:format("http://127.0.0.1:~p", [MeiliPort]))),
        true = os:putenv("BINDING_AI_SEARCH_API_KEY", "meili-master-key"),
        true = os:putenv("BINDING_AI_SEARCH_PROVIDER", "meilisearch"),
        true = os:putenv("BINDING_AI_BASE_URL", lists:flatten(io_lib:format("http://127.0.0.1:~p", [LlmPort]))),
        true = os:putenv("BINDING_AI_API_KEY", "llm-secret"),

        %% Search translates Meilisearch hits + pagination
        {200, SResp} = http_json(post, Port, "/rpc/v1/native/ai_search/search", #{
            <<"instance">> => <<"docs-idx">>,
            <<"query">> => <<"durable objects">>,
            <<"max_num_results">> => 1
        }),
        SRes = maps:get(<<"result">>, SResp),
        ?assertEqual(true, maps:get(<<"has_more">>, SRes)),
        ?assertEqual(<<"1">>, maps:get(<<"next_page">>, SRes)),
        [Hit] = maps:get(<<"data">>, SRes),
        ?assertEqual(<<"do-1">>, maps:get(<<"file_id">>, Hit)),
        ?assertEqual(0.91, maps:get(<<"score">>, Hit)),
        ?assertEqual(#{<<"category">> => <<"storage">>}, maps:get(<<"attributes">>, Hit)),
        receive
            {meili_req, <<"POST">>, <<"/indexes/docs-idx/search">>, MHdrs, _} ->
                ?assertEqual(<<"Bearer meili-master-key">>, maps:get(<<"authorization">>, MHdrs))
        after 2000 ->
            error(missing_meili_search)
        end,

        %% ai_search combines Meilisearch retrieval + LLM /chat/completions synthesis
        {200, RagResp} = http_json(post, Port, "/rpc/v1/native/ai_search/ai_search", #{
            <<"instance">> => <<"docs-idx">>,
            <<"query">> => <<"durable objects">>,
            <<"model">> => <<"gpt-4o-mini">>
        }),
        RagRes = maps:get(<<"result">>, RagResp),
        ?assertEqual(<<"Synthesized: Durable Objects coordinate state.">>, maps:get(<<"response">>, RagRes)),
        ?assertEqual(<<"gpt-4o-mini">>, maps:get(<<"model">>, RagRes)),
        ?assertEqual(1, length(maps:get(<<"data">>, RagRes))),
        receive
            {llm_req, <<"POST">>, <<"/chat/completions">>, LlmHdrs, LlmBody} ->
                ?assertEqual(<<"Bearer llm-secret">>, maps:get(<<"authorization">>, LlmHdrs)),
                ?assertNotEqual(nomatch, binary:match(LlmBody, <<"strongly consistent coordination">>))
        after 2000 ->
            error(missing_llm_request)
        end,
        drain_mock(),

        %% Index, delete & list_instances
        {200, IdxResp} = http_json(post, Port, "/rpc/v1/native/ai_search/index_document", #{
            <<"instance">> => <<"docs-idx">>, <<"id">> => <<"do-1">>, <<"text">> => <<"hello">>
        }),
        ?assertEqual(true, maps:get(<<"indexed">>, maps:get(<<"result">>, IdxResp))),

        {200, DelResp} = http_json(post, Port, "/rpc/v1/native/ai_search/delete_document", #{
            <<"instance">> => <<"docs-idx">>, <<"id">> => <<"do-1">>
        }),
        ?assertEqual(true, maps:get(<<"deleted">>, maps:get(<<"result">>, DelResp))),

        {200, ListResp} = http_json(post, Port, "/rpc/v1/native/ai_search/list_instances", #{}),
        ?assertEqual([#{<<"name">> => <<"docs-idx">>}], maps:get(<<"instances">>, maps:get(<<"result">>, ListResp)))
    after
        stop_mock_http(MeiliPid),
        stop_mock_http(LlmPid),
        clear_env()
    end.

%%%===================================================================
%%% 5. Qdrant Provider E2E
%%%===================================================================

test_qdrant_provider_e2e(#{http_port := Port}) ->
    clear_env(),
    Self = self(),
    {QdrantPid, QdrantPort} = start_mock_http(fun(Method, Path, Hdrs, Body) ->
        Self ! {qdrant_req, Method, Path, Hdrs, Body},
        case {Method, Path} of
            {<<"POST">>, <<"/collections/kb/points/query">>} ->
                {200, #{
                    <<"status">> => <<"ok">>,
                    <<"result">> => #{
                        <<"points">> => [
                            #{
                                <<"id">> => <<"pt-1">>,
                                <<"score">> => 0.87,
                                <<"payload">> => #{
                                    <<"file_id">> => <<"guide-1">>,
                                    <<"filename">> => <<"guide.md">>,
                                    <<"text">> => <<"Qdrant powers semantic search.">>,
                                    <<"lang">> => <<"en">>
                                }
                            }
                        ]
                    }
                }};
            {<<"POST">>, <<"/collections/kb/points/search">>} ->
                {200, #{
                    <<"status">> => <<"ok">>,
                    <<"result">> => [
                        #{
                            <<"id">> => <<"pt-2">>,
                            <<"score">> => 0.99,
                            <<"payload">> => #{
                                <<"filename">> => <<"vec.md">>,
                                <<"text">> => <<"Vector match.">>
                            }
                        }
                    ]
                }};
            {<<"PUT">>, <<"/collections/kb/points?wait=true">>} ->
                {200, #{<<"status">> => <<"ok">>}};
            {<<"POST">>, <<"/collections/kb/points/delete?wait=true">>} ->
                {200, #{<<"status">> => <<"ok">>}};
            {<<"GET">>, <<"/collections">>} ->
                {200, #{<<"result">> => #{<<"collections">> => [#{<<"name">> => <<"kb">>}]}}};
            _ ->
                {404, #{<<"status">> => <<"error">>}}
        end
    end),
    try
        true = os:putenv("BINDING_AI_SEARCH_ENDPOINT", lists:flatten(io_lib:format("http://127.0.0.1:~p", [QdrantPort]))),
        true = os:putenv("BINDING_AI_SEARCH_API_KEY", "qdrant-key-123"),
        true = os:putenv("BINDING_AI_SEARCH_PROVIDER", "qdrant"),

        %% Text search uses /points/query with api-key header
        {200, QResp} = http_json(post, Port, "/rpc/v1/native/ai_search/search", #{
            <<"instance">> => <<"kb">>,
            <<"query">> => <<"semantic search">>
        }),
        [Pt1] = maps:get(<<"data">>, maps:get(<<"result">>, QResp)),
        ?assertEqual(<<"guide-1">>, maps:get(<<"file_id">>, Pt1)),
        ?assertEqual(<<"guide.md">>, maps:get(<<"filename">>, Pt1)),
        ?assertEqual(0.87, maps:get(<<"score">>, Pt1)),
        ?assertEqual(#{<<"lang">> => <<"en">>}, maps:get(<<"attributes">>, Pt1)),
        receive
            {qdrant_req, <<"POST">>, <<"/collections/kb/points/query">>, QHdrs, _} ->
                ?assertEqual(<<"qdrant-key-123">>, maps:get(<<"api-key">>, QHdrs)),
                ?assertEqual(<<"Bearer qdrant-key-123">>, maps:get(<<"authorization">>, QHdrs))
        after 2000 ->
            error(missing_qdrant_query)
        end,

        %% Vector search uses /points/search
        {200, VResp} = http_json(post, Port, "/rpc/v1/native/ai_search/search", #{
            <<"instance">> => <<"kb">>,
            <<"vector">> => [0.1, 0.2, 0.3]
        }),
        [Pt2] = maps:get(<<"data">>, maps:get(<<"result">>, VResp)),
        ?assertEqual(<<"pt-2">>, maps:get(<<"file_id">>, Pt2)),
        drain_mock(),

        %% Extractive RAG fallback (no BINDING_AI_BASE_URL set)
        {200, RagResp} = http_json(post, Port, "/rpc/v1/native/ai_search/ai_search", #{
            <<"instance">> => <<"kb">>,
            <<"query">> => <<"what powers semantic search">>
        }),
        RagRes = maps:get(<<"result">>, RagResp),
        ?assertEqual(<<"Qdrant powers semantic search.">>, maps:get(<<"response">>, RagRes)),
        drain_mock(),

        %% Index, delete & list_instances
        {200, _} = http_json(post, Port, "/rpc/v1/native/ai_search/index_document", #{
            <<"instance">> => <<"kb">>, <<"id">> => <<"pt-1">>, <<"text">> => <<"Qdrant doc">>, <<"vector">> => [0.5, 0.5]
        }),
        {200, _} = http_json(post, Port, "/rpc/v1/native/ai_search/delete_document", #{
            <<"instance">> => <<"kb">>, <<"id">> => <<"pt-1">>
        }),
        {200, ColsResp} = http_json(post, Port, "/rpc/v1/native/ai_search/list_instances", #{}),
        ?assertEqual([#{<<"name">> => <<"kb">>}], maps:get(<<"instances">>, maps:get(<<"result">>, ColsResp)))
    after
        stop_mock_http(QdrantPid),
        clear_env()
    end.

%%%===================================================================
%%% 6. BINDINGS_CONFIG_JSON Resolution & Error Handling
%%%===================================================================

test_json_config_and_errors(#{http_port := Port}) ->
    clear_env(),
    {MockPid, MockPort} = start_mock_http(fun(_Method, _Path, _Hdrs, _Body) ->
        {502, #{<<"error">> => <<"upstream_bad_gateway">>}}
    end),
    try
        Endpoint = lists:flatten(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        JsonCfg = binary_to_list(workerd_rpc_config:json_encode(#{
            <<"ai_search">> => #{
                <<"enabled">> => true,
                <<"provider">> => <<"http">>,
                <<"endpoint">> => list_to_binary(Endpoint),
                <<"apiKey">> => <<"json-key">>
            }
        })),
        true = os:putenv("BINDINGS_CONFIG_JSON", JsonCfg),

        {ok, Entry} = workerd_native_bindings:get_binding(<<"ai_search">>),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, Entry)),
        ?assertEqual(<<"http">>, maps:get(<<"downstream_provider">>, Entry)),

        %% Missing query -> 400 invalid_argument
        {400, BadArg} = http_json(post, Port, "/rpc/v1/native/ai_search/search", #{}),
        ?assertEqual(<<"invalid_argument">>, maps:get(<<"code">>, maps:get(<<"error">>, BadArg))),

        %% Unsupported op -> 400 unsupported_op
        {400, BadOp} = http_json(post, Port, "/rpc/v1/native/ai_search/no_such_op", #{}),
        ?assertEqual(<<"unsupported_op">>, maps:get(<<"code">>, maps:get(<<"error">>, BadOp))),

        %% Downstream 502 -> downstream_error
        {400, DownErr} = http_json(post, Port, "/rpc/v1/native/ai_search/search", #{<<"query">> => <<"boom">>}),
        ?assertEqual(<<"downstream_error">>, maps:get(<<"code">>, maps:get(<<"error">>, DownErr)))
    after
        stop_mock_http(MockPid),
        clear_env()
    end.

%%%===================================================================
%%% Test Helpers (Local Mock HTTP Server & Client)
%%%===================================================================

clear_env() ->
    Vars = [
        "BINDING_AI_SEARCH_ENDPOINT",
        "BINDING_AI_SEARCH_API_KEY",
        "BINDING_AI_SEARCH_PROVIDER",
        "BINDING_AI_SEARCH_ENABLED",
        "BINDING_AI_SEARCH_TIMEOUT_MS",
        "BINDING_AI_BASE_URL",
        "BINDING_AI_API_KEY",
        "BINDINGS_CONFIG_JSON"
    ],
    lists:foreach(fun(V) -> os:unsetenv(V) end, Vars).

drain_mock() ->
    receive
        {mock_req, _, _, _, _} -> drain_mock();
        {meili_req, _, _, _, _} -> drain_mock();
        {llm_req, _, _, _, _} -> drain_mock();
        {qdrant_req, _, _, _, _} -> drain_mock()
    after 0 ->
        ok
    end.

http_json(Method, Port, Path, BodyMap) ->
    _ = application:ensure_all_started(inets),
    Url = lists:flatten(io_lib:format("http://127.0.0.1:~p~s", [Port, Path])),
    Res = case Method of
        post ->
            BodyBin = workerd_rpc_config:json_encode(BodyMap),
            httpc:request(post, {Url, [], "application/json", BodyBin}, [{timeout, 5000}], [{body_format, binary}]);
        get ->
            httpc:request(get, {Url, []}, [{timeout, 5000}], [{body_format, binary}])
    end,
    {ok, {{_, Status, _}, _, RespBin}} = Res,
    {ok, Decoded} = workerd_rpc_config:json_decode(RespBin),
    {Status, Decoded}.

start_mock_http(HandlerFun) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Listen),
    Pid = spawn_link(fun() -> mock_accept_loop(Listen, HandlerFun) end),
    {Pid, Port}.

stop_mock_http(Pid) ->
    Pid ! stop,
    ok.

mock_accept_loop(Listen, HandlerFun) ->
    receive
        stop ->
            gen_tcp:close(Listen),
            ok
    after 0 ->
        case gen_tcp:accept(Listen, 50) of
            {ok, Sock} ->
                spawn(fun() -> handle_mock_conn(Sock, HandlerFun) end),
                mock_accept_loop(Listen, HandlerFun);
            {error, timeout} ->
                mock_accept_loop(Listen, HandlerFun);
            {error, _} ->
                gen_tcp:close(Listen),
                ok
        end
    end.

handle_mock_conn(Sock, HandlerFun) ->
    try
        case read_http_request(Sock, <<>>) of
            {ok, Method, Path, Headers, Body} ->
                {Status, RespTerm} = HandlerFun(Method, Path, Headers, Body),
                RespBody = workerd_rpc_config:json_encode(RespTerm),
                StatusLine = io_lib:format("HTTP/1.1 ~p OK\r\n", [Status]),
                Resp = [
                    StatusLine,
                    "Content-Type: application/json\r\n",
                    io_lib:format("Content-Length: ~p\r\n", [byte_size(RespBody)]),
                    "Connection: close\r\n\r\n",
                    RespBody
                ],
                _ = gen_tcp:send(Sock, Resp);
            error ->
                ok
        end
    after
        gen_tcp:close(Sock)
    end.

read_http_request(Sock, Acc) ->
    case binary:split(Acc, <<"\r\n\r\n">>) of
        [HeadPart, Rest] ->
            [ReqLine | HdrLines] = binary:split(HeadPart, <<"\r\n">>, [global]),
            [Method, Path | _] = binary:split(ReqLine, <<" ">>, [global]),
            Headers = lists:foldl(
                fun(Line, Map) ->
                    case binary:split(Line, <<":">>) of
                        [K, V] ->
                            Map#{string:lowercase(string:trim(K)) => string:trim(V)};
                        _ ->
                            Map
                    end
                end,
                #{},
                HdrLines
            ),
            ContentLen = workerd_rpc_config:to_integer(maps:get(<<"content-length">>, Headers, <<"0">>), 0),
            Body = read_exact(Sock, Rest, ContentLen),
            {ok, Method, Path, Headers, Body};
        _ ->
            case gen_tcp:recv(Sock, 0, 2000) of
                {ok, Chunk} -> read_http_request(Sock, <<Acc/binary, Chunk/binary>>);
                _ -> error
            end
    end.

read_exact(_Sock, Buf, Target) when byte_size(Buf) >= Target ->
    <<Body:Target/binary, _/binary>> = Buf,
    Body;
read_exact(Sock, Buf, Target) ->
    case gen_tcp:recv(Sock, 0, 2000) of
        {ok, Chunk} -> read_exact(Sock, <<Buf/binary, Chunk/binary>>, Target);
        _ -> Buf
    end.
