-module(workerd_binding_ai_search).
-behaviour(workerd_native_binding).

%% Cloudflare AI Search / AutoRAG native binding plugin (docs/BINDINGS_MATRIX.md §2.2).
%%
%% Real downstream connector supporting:
%%   - qdrant      (Qdrant REST API: /collections/:instance/points/{query,search,delete})
%%   - meilisearch (Meilisearch REST API: /indexes/:instance/{search,documents})
%%   - http        (Generic AI Search / AutoRAG HTTP service: /search, /ai-search, /chat/completions)
%%
%% Required downstream configuration:
%%   - BINDING_AI_SEARCH_ENDPOINT (or bindings.ai_search.endpoint in BINDINGS_CONFIG_JSON)
%% Optional configuration:
%%   - BINDING_AI_SEARCH_API_KEY  (or bindings.ai_search.apiKey)
%%   - BINDING_AI_SEARCH_PROVIDER (qdrant | meilisearch | http; default: qdrant)
%%   - BINDING_AI_BASE_URL + BINDING_AI_API_KEY (optional OpenAI-compatible LLM for RAG synthesis)

-export([
    info/0,
    init/1,
    handle_rpc/3,
    stats/0
]).

-define(STATS_TAB, workerd_binding_ai_search_stats).
-define(DEFAULT_TIMEOUT_MS, 15000).
-define(DEFAULT_MAX_RESULTS, 10).
-define(DEFAULT_MODEL, <<"@cf/meta/llama-3.1-8b-instruct">>).

%%%===================================================================
%%% workerd_native_binding callbacks
%%%===================================================================

info() ->
    Cfg = resolve_config(#{}),
    #{
        key => <<"ai_search">>,
        name => <<"AI Search">>,
        wrangler_types => [<<"ai_search">>, <<"ai_search_namespace">>],
        category => <<"AI & ML">>,
        description => <<"Managed RAG search and chat completions over indexed documents (AutoRAG / AI Search)">>,
        toml_block => <<"[[ai_search]]">>,
        docs_url => <<"https://developers.cloudflare.com/ai-search/api/search/workers-binding/">>,
        default_enabled => true,
        backend => <<"downstream_http">>,
        methods => [
            <<"search">>,
            <<"ai_search">>,
            <<"chat_completions">>,
            <<"index_document">>,
            <<"delete_document">>,
            <<"list_instances">>
        ],
        requires_downstream => true,
        downstream_configured => is_configured(Cfg),
        downstream_provider => maps:get(provider, Cfg),
        downstream_hint => downstream_hint()
    }.

init(_Config) ->
    ensure_stats_table(),
    ok.

stats() ->
    Cfg = resolve_config(#{}),
    #{
        <<"requires_downstream">> => true,
        <<"downstream_configured">> => is_configured(Cfg),
        <<"downstream_provider">> => maps:get(provider, Cfg),
        <<"downstream_hint">> => downstream_hint(),
        <<"resource_count">> => observed_instance_count()
    }.

handle_rpc(Op, Payload0, Meta0) ->
    Payload = workerd_rpc_config:ensure_map(Payload0),
    Meta = workerd_rpc_config:ensure_map(Meta0),
    Cfg = resolve_config(Meta),
    case is_configured(Cfg) of
        false ->
            {error, <<"downstream_not_configured">>, downstream_hint()};
        true ->
            ensure_http_started(),
            Instance = resolve_instance(Payload, Meta),
            record_instance(Instance),
            dispatch_op(Op, Cfg, Instance, Payload)
    end.

%%%===================================================================
%%% Operation Dispatch
%%%===================================================================

dispatch_op(<<"search">>, Cfg, Instance, Payload) ->
    Query = extract_query(Payload),
    Vector = maps:get(<<"vector">>, Payload, undefined),
    case Query =:= <<>> andalso not is_list(Vector) of
        true ->
            {error, <<"invalid_argument">>, <<"Missing required parameter 'query'">>};
        false ->
            provider_search(maps:get(provider, Cfg), Cfg, Instance, Payload, Query)
    end;

dispatch_op(<<"ai_search">>, Cfg, Instance, Payload) ->
    Query = extract_query(Payload),
    case Query of
        <<>> ->
            {error, <<"invalid_argument">>, <<"Missing required parameter 'query'">>};
        _ ->
            provider_ai_search(maps:get(provider, Cfg), Cfg, Instance, Payload, Query)
    end;

dispatch_op(<<"chat_completions">>, Cfg, Instance, Payload) ->
    Messages = extract_messages(Payload),
    Query = case extract_query(Payload) of
        <<>> -> extract_last_user_query(Messages);
        Q -> Q
    end,
    case Messages =:= [] andalso Query =:= <<>> of
        true ->
            {error, <<"invalid_argument">>, <<"Missing required parameter 'messages' or 'query'">>};
        false ->
            EffectiveMessages = case Messages of
                [] -> [#{<<"role">> => <<"user">>, <<"content">> => Query}];
                _ -> Messages
            end,
            provider_chat_completions(maps:get(provider, Cfg), Cfg, Instance, Payload, EffectiveMessages, Query)
    end;

dispatch_op(<<"index_document">>, Cfg, Instance, Payload) ->
    provider_index_document(maps:get(provider, Cfg), Cfg, Instance, Payload);

dispatch_op(<<"delete_document">>, Cfg, Instance, Payload) ->
    DocId = pick_bin(Payload, [<<"id">>, <<"file_id">>, <<"document_id">>], <<>>),
    case DocId of
        <<>> ->
            {error, <<"invalid_argument">>, <<"Missing required parameter 'id' or 'file_id'">>};
        _ ->
            provider_delete_document(maps:get(provider, Cfg), Cfg, Instance, DocId)
    end;

dispatch_op(<<"list_instances">>, Cfg, _Instance, _Payload) ->
    provider_list_instances(maps:get(provider, Cfg), Cfg);

dispatch_op(Op, _Cfg, _Instance, _Payload) ->
    {error, <<"unsupported_op">>,
     <<"AI Search binding does not support op '", (workerd_rpc_config:to_binary(Op))/binary, "'">>}.

%%%===================================================================
%%% Provider: Generic HTTP AI Search / AutoRAG Service
%%%===================================================================

provider_search(<<"http">>, Cfg, Instance, Payload, Query) ->
    Url = build_url(Cfg, <<"/search">>),
    ReqBody = Payload#{
        <<"instance">> => Instance,
        <<"query">> => Query,
        <<"max_num_results">> => resolve_limit(Payload)
    },
    Headers = auth_headers(<<"http">>, Cfg) ++ instance_headers(Instance),
    case http_json_request(post, Url, Headers, ReqBody, Cfg) of
        {ok, RespMap} when is_map(RespMap) ->
            {ok, normalize_http_search_response(Query, RespMap)};
        {ok, Other} ->
            {ok, #{
                <<"search_query">> => Query,
                <<"data">> => normalize_generic_items(Other),
                <<"has_more">> => false,
                <<"next_page">> => null
            }};
        {error, _, _} = Err ->
            Err
    end;

%%%===================================================================
%%% Provider: Meilisearch
%%%===================================================================

provider_search(<<"meilisearch">>, Cfg, Instance, Payload, Query) ->
    EncInst = encode_path_segment(Instance),
    Url = build_url(Cfg, <<"/indexes/", EncInst/binary, "/search">>),
    Limit = resolve_limit(Payload),
    ReqBody0 = #{
        <<"q">> => Query,
        <<"limit">> => Limit,
        <<"showRankingScore">> => true
    },
    ReqBody1 = case maps:get(<<"filters">>, Payload, maps:get(<<"filter">>, Payload, undefined)) of
        undefined -> ReqBody0;
        null -> ReqBody0;
        FilterVal -> ReqBody0#{<<"filter">> => FilterVal}
    end,
    ReqBody = case maps:get(<<"offset">>, Payload, undefined) of
        Off when is_integer(Off), Off >= 0 -> ReqBody1#{<<"offset">> => Off};
        _ -> ReqBody1
    end,
    Headers = auth_headers(<<"meilisearch">>, Cfg),
    case http_json_request(post, Url, Headers, ReqBody, Cfg) of
        {ok, RespMap} when is_map(RespMap) ->
            Hits = ensure_list(maps:get(<<"hits">>, RespMap, [])),
            ReturnedQuery = pick_bin(RespMap, [<<"query">>], Query),
            TotalEst = workerd_rpc_config:to_integer(
                maps:get(<<"estimatedTotalHits">>, RespMap, maps:get(<<"totalHits">>, RespMap, length(Hits))),
                length(Hits)
            ),
            Offset = workerd_rpc_config:to_integer(maps:get(<<"offset">>, RespMap, 0), 0),
            HasMore = (Offset + length(Hits)) < TotalEst,
            NextPage = case HasMore of
                true -> integer_to_binary(Offset + length(Hits));
                false -> null
            end,
            Data = [normalize_hit_to_cf_item(H, Idx) || {Idx, H} <- lists:enumerate(Hits)],
            {ok, #{
                <<"search_query">> => ReturnedQuery,
                <<"data">> => Data,
                <<"has_more">> => HasMore,
                <<"next_page">> => NextPage
            }};
        {ok, _} ->
            {ok, #{<<"search_query">> => Query, <<"data">> => [], <<"has_more">> => false, <<"next_page">> => null}};
        {error, _, _} = Err ->
            Err
    end;

%%%===================================================================
%%% Provider: Qdrant
%%%===================================================================

provider_search(<<"qdrant">>, Cfg, Instance, Payload, Query) ->
    EncInst = encode_path_segment(Instance),
    Limit = resolve_limit(Payload),
    Vector = maps:get(<<"vector">>, Payload, undefined),
    {Path, ReqBody0} = case is_list(Vector) of
        true ->
            {<<"/collections/", EncInst/binary, "/points/search">>, #{
                <<"vector">> => Vector,
                <<"limit">> => Limit,
                <<"with_payload">> => true
            }};
        false ->
            {<<"/collections/", EncInst/binary, "/points/query">>, #{
                <<"query">> => #{<<"text">> => Query},
                <<"limit">> => Limit,
                <<"with_payload">> => true
            }}
    end,
    ReqBody = case maps:get(<<"filters">>, Payload, maps:get(<<"filter">>, Payload, undefined)) of
        undefined -> ReqBody0;
        null -> ReqBody0;
        FilterVal -> ReqBody0#{<<"filter">> => FilterVal}
    end,
    Url = build_url(Cfg, Path),
    Headers = auth_headers(<<"qdrant">>, Cfg),
    case http_json_request(post, Url, Headers, ReqBody, Cfg) of
        {ok, RespMap} when is_map(RespMap) ->
            Points = extract_qdrant_points(RespMap),
            Data = [normalize_qdrant_point(P, Idx) || {Idx, P} <- lists:enumerate(Points)],
            {ok, #{
                <<"search_query">> => Query,
                <<"data">> => Data,
                <<"has_more">> => false,
                <<"next_page">> => null
            }};
        {ok, _} ->
            {ok, #{<<"search_query">> => Query, <<"data">> => [], <<"has_more">> => false, <<"next_page">> => null}};
        {error, _, _} = Err ->
            Err
    end;

provider_search(Other, Cfg, Instance, Payload, Query) ->
    %% Treat unknown custom provider names as generic HTTP connector.
    provider_search(<<"http">>, Cfg#{provider => Other}, Instance, Payload, Query).

%%%===================================================================
%%% AI Search (RAG) & Chat Completions
%%%===================================================================

provider_ai_search(<<"http">>, Cfg, Instance, Payload, Query) ->
    Url = build_url(Cfg, <<"/ai-search">>),
    Model = pick_bin(Payload, [<<"model">>], ?DEFAULT_MODEL),
    ReqBody = Payload#{
        <<"instance">> => Instance,
        <<"query">> => Query,
        <<"model">> => Model,
        <<"max_num_results">> => resolve_limit(Payload)
    },
    Headers = auth_headers(<<"http">>, Cfg) ++ instance_headers(Instance),
    case http_json_request(post, Url, Headers, ReqBody, Cfg) of
        {ok, RespMap} when is_map(RespMap) ->
            {ok, normalize_http_rag_response(Query, Model, RespMap)};
        {ok, Other} ->
            {ok, #{
                <<"response">> => workerd_rpc_config:to_binary(Other),
                <<"search_query">> => Query,
                <<"data">> => [],
                <<"model">> => Model,
                <<"has_more">> => false,
                <<"next_page">> => null
            }};
        {error, _, _} = Err ->
            Err
    end;

provider_ai_search(Provider, Cfg, Instance, Payload, Query) ->
    case provider_search(Provider, Cfg, Instance, Payload, Query) of
        {ok, SearchRes} ->
            Model = pick_bin(Payload, [<<"model">>], ?DEFAULT_MODEL),
            SystemPrompt = pick_bin(Payload, [<<"system_prompt">>], <<>>),
            Messages = [#{<<"role">> => <<"user">>, <<"content">> => Query}],
            synthesize_rag_response(Cfg, Query, Messages, SystemPrompt, Model, SearchRes);
        {error, _, _} = Err ->
            Err
    end.

provider_chat_completions(<<"http">>, Cfg, Instance, Payload, Messages, Query) ->
    Url = build_url(Cfg, <<"/chat/completions">>),
    Model = pick_bin(Payload, [<<"model">>], ?DEFAULT_MODEL),
    ReqBody = Payload#{
        <<"instance">> => Instance,
        <<"messages">> => Messages,
        <<"model">> => Model,
        <<"max_num_results">> => resolve_limit(Payload)
    },
    Headers = auth_headers(<<"http">>, Cfg) ++ instance_headers(Instance),
    case http_json_request(post, Url, Headers, ReqBody, Cfg) of
        {ok, RespMap} when is_map(RespMap) ->
            {ok, normalize_http_rag_response(Query, Model, RespMap)};
        {ok, Other} ->
            {ok, #{
                <<"response">> => workerd_rpc_config:to_binary(Other),
                <<"search_query">> => Query,
                <<"data">> => [],
                <<"model">> => Model
            }};
        {error, _, _} = Err ->
            Err
    end;

provider_chat_completions(Provider, Cfg, Instance, Payload, Messages, Query) ->
    case provider_search(Provider, Cfg, Instance, Payload, Query) of
        {ok, SearchRes} ->
            Model = pick_bin(Payload, [<<"model">>], ?DEFAULT_MODEL),
            SystemPrompt = pick_bin(Payload, [<<"system_prompt">>], <<>>),
            synthesize_rag_response(Cfg, Query, Messages, SystemPrompt, Model, SearchRes);
        {error, _, _} = Err ->
            Err
    end.

%%%===================================================================
%%% Document Indexing, Deletion & Instance Listing
%%%===================================================================

provider_index_document(<<"http">>, Cfg, Instance, Payload) ->
    Url = build_url(Cfg, <<"/documents">>),
    ReqBody = Payload#{<<"instance">> => Instance},
    Headers = auth_headers(<<"http">>, Cfg) ++ instance_headers(Instance),
    case http_json_request(post, Url, Headers, ReqBody, Cfg) of
        {ok, RespMap} when is_map(RespMap) ->
            {ok, RespMap#{<<"indexed">> => maps:get(<<"indexed">>, RespMap, true), <<"instance">> => Instance}};
        {ok, _} ->
            {ok, #{<<"indexed">> => true, <<"instance">> => Instance}};
        {error, _, _} = Err ->
            Err
    end;

provider_index_document(<<"meilisearch">>, Cfg, Instance, Payload) ->
    EncInst = encode_path_segment(Instance),
    Url = build_url(Cfg, <<"/indexes/", EncInst/binary, "/documents">>),
    Doc = normalize_index_doc(Payload),
    Headers = auth_headers(<<"meilisearch">>, Cfg),
    case http_json_request(post, Url, Headers, [Doc], Cfg) of
        {ok, RespMap} when is_map(RespMap) ->
            {ok, #{
                <<"indexed">> => true,
                <<"instance">> => Instance,
                <<"id">> => maps:get(<<"id">>, Doc),
                <<"downstream">> => RespMap
            }};
        {ok, _} ->
            {ok, #{<<"indexed">> => true, <<"instance">> => Instance, <<"id">> => maps:get(<<"id">>, Doc)}};
        {error, _, _} = Err ->
            Err
    end;

provider_index_document(<<"qdrant">>, Cfg, Instance, Payload) ->
    EncInst = encode_path_segment(Instance),
    Url = build_url(Cfg, <<"/collections/", EncInst/binary, "/points?wait=true">>),
    DocId = pick_bin(Payload, [<<"id">>, <<"file_id">>], generate_id()),
    Text = pick_bin(Payload, [<<"text">>, <<"content">>], <<>>),
    Filename = pick_bin(Payload, [<<"filename">>, <<"title">>], DocId),
    Attrs = workerd_rpc_config:ensure_map(maps:get(<<"attributes">>, Payload, #{})),
    PointPayload = Attrs#{
        <<"file_id">> => DocId,
        <<"filename">> => Filename,
        <<"text">> => Text
    },
    Point0 = #{
        <<"id">> => DocId,
        <<"payload">> => PointPayload
    },
    Point = case maps:get(<<"vector">>, Payload, undefined) of
        Vec when is_list(Vec) -> Point0#{<<"vector">> => Vec};
        _ -> Point0#{<<"vector">> => #{<<"text">> => Text}}
    end,
    Headers = auth_headers(<<"qdrant">>, Cfg),
    case http_json_request(put, Url, Headers, #{<<"points">> => [Point]}, Cfg) of
        {ok, RespMap} when is_map(RespMap) ->
            {ok, #{
                <<"indexed">> => true,
                <<"instance">> => Instance,
                <<"id">> => DocId,
                <<"downstream">> => RespMap
            }};
        {ok, _} ->
            {ok, #{<<"indexed">> => true, <<"instance">> => Instance, <<"id">> => DocId}};
        {error, _, _} = Err ->
            Err
    end;

provider_index_document(Other, Cfg, Instance, Payload) ->
    provider_index_document(<<"http">>, Cfg#{provider => Other}, Instance, Payload).

provider_delete_document(<<"http">>, Cfg, Instance, DocId) ->
    EncId = encode_path_segment(DocId),
    EncInst = encode_path_segment(Instance),
    Url = build_url(Cfg, <<"/documents/", EncId/binary, "?instance=", EncInst/binary>>),
    Headers = auth_headers(<<"http">>, Cfg) ++ instance_headers(Instance),
    case http_json_request(delete, Url, Headers, undefined, Cfg) of
        {ok, RespMap} when is_map(RespMap) ->
            {ok, RespMap#{<<"deleted">> => maps:get(<<"deleted">>, RespMap, true), <<"id">> => DocId, <<"instance">> => Instance}};
        {ok, _} ->
            {ok, #{<<"deleted">> => true, <<"id">> => DocId, <<"instance">> => Instance}};
        {error, _, _} = Err ->
            Err
    end;

provider_delete_document(<<"meilisearch">>, Cfg, Instance, DocId) ->
    EncInst = encode_path_segment(Instance),
    EncId = encode_path_segment(DocId),
    Url = build_url(Cfg, <<"/indexes/", EncInst/binary, "/documents/", EncId/binary>>),
    Headers = auth_headers(<<"meilisearch">>, Cfg),
    case http_json_request(delete, Url, Headers, undefined, Cfg) of
        {ok, RespMap} when is_map(RespMap) ->
            {ok, #{<<"deleted">> => true, <<"id">> => DocId, <<"instance">> => Instance, <<"downstream">> => RespMap}};
        {ok, _} ->
            {ok, #{<<"deleted">> => true, <<"id">> => DocId, <<"instance">> => Instance}};
        {error, _, _} = Err ->
            Err
    end;

provider_delete_document(<<"qdrant">>, Cfg, Instance, DocId) ->
    EncInst = encode_path_segment(Instance),
    Url = build_url(Cfg, <<"/collections/", EncInst/binary, "/points/delete?wait=true">>),
    Headers = auth_headers(<<"qdrant">>, Cfg),
    case http_json_request(post, Url, Headers, #{<<"points">> => [DocId]}, Cfg) of
        {ok, RespMap} when is_map(RespMap) ->
            {ok, #{<<"deleted">> => true, <<"id">> => DocId, <<"instance">> => Instance, <<"downstream">> => RespMap}};
        {ok, _} ->
            {ok, #{<<"deleted">> => true, <<"id">> => DocId, <<"instance">> => Instance}};
        {error, _, _} = Err ->
            Err
    end;

provider_delete_document(Other, Cfg, Instance, DocId) ->
    provider_delete_document(<<"http">>, Cfg#{provider => Other}, Instance, DocId).

provider_list_instances(<<"http">>, Cfg) ->
    Url = build_url(Cfg, <<"/instances">>),
    Headers = auth_headers(<<"http">>, Cfg),
    case http_json_request(get, Url, Headers, undefined, Cfg) of
        {ok, RespMap} when is_map(RespMap) ->
            Instances = ensure_list(maps:get(<<"instances">>, RespMap, maps:get(<<"data">>, RespMap, []))),
            {ok, #{<<"instances">> => Instances, <<"provider">> => <<"http">>}};
        {ok, List} when is_list(List) ->
            {ok, #{<<"instances">> => List, <<"provider">> => <<"http">>}};
        {error, _, _} = Err ->
            Err
    end;

provider_list_instances(<<"meilisearch">>, Cfg) ->
    Url = build_url(Cfg, <<"/indexes">>),
    Headers = auth_headers(<<"meilisearch">>, Cfg),
    case http_json_request(get, Url, Headers, undefined, Cfg) of
        {ok, RespMap} when is_map(RespMap) ->
            Raw = ensure_list(maps:get(<<"results">>, RespMap, [])),
            Instances = [#{<<"name">> => pick_bin(M, [<<"uid">>, <<"name">>], <<>>)} || M <- Raw, is_map(M)],
            {ok, #{<<"instances">> => Instances, <<"provider">> => <<"meilisearch">>}};
        {ok, List} when is_list(List) ->
            Instances = [#{<<"name">> => pick_bin(M, [<<"uid">>, <<"name">>], <<>>)} || M <- List, is_map(M)],
            {ok, #{<<"instances">> => Instances, <<"provider">> => <<"meilisearch">>}};
        {error, _, _} = Err ->
            Err
    end;

provider_list_instances(<<"qdrant">>, Cfg) ->
    Url = build_url(Cfg, <<"/collections">>),
    Headers = auth_headers(<<"qdrant">>, Cfg),
    case http_json_request(get, Url, Headers, undefined, Cfg) of
        {ok, RespMap} when is_map(RespMap) ->
            ResultObj = workerd_rpc_config:ensure_map(maps:get(<<"result">>, RespMap, #{})),
            Cols = ensure_list(maps:get(<<"collections">>, ResultObj, [])),
            Instances = [#{<<"name">> => pick_bin(M, [<<"name">>], <<>>)} || M <- Cols, is_map(M)],
            {ok, #{<<"instances">> => Instances, <<"provider">> => <<"qdrant">>}};
        {ok, _} ->
            {ok, #{<<"instances">> => [], <<"provider">> => <<"qdrant">>}};
        {error, _, _} = Err ->
            Err
    end;

provider_list_instances(Other, Cfg) ->
    provider_list_instances(<<"http">>, Cfg#{provider => Other}).

%%%===================================================================
%%% Optional LLM Synthesis for Qdrant / Meilisearch RAG
%%%===================================================================

synthesize_rag_response(Cfg, Query, Messages, SystemPrompt, Model, SearchRes) ->
    Data = ensure_list(maps:get(<<"data">>, SearchRes, [])),
    SearchQuery = maps:get(<<"search_query">>, SearchRes, Query),
    HasMore = maps:get(<<"has_more">>, SearchRes, false),
    NextPage = maps:get(<<"next_page">>, SearchRes, null),
    case maps:get(ai_base_url, Cfg, <<>>) of
        <<>> ->
            ResponseText = build_extractive_answer(Query, Data),
            {ok, #{
                <<"response">> => ResponseText,
                <<"search_query">> => SearchQuery,
                <<"data">> => Data,
                <<"model">> => Model,
                <<"has_more">> => HasMore,
                <<"next_page">> => NextPage
            }};
        AiBaseUrl ->
            ContextText = build_context_snippets(Data),
            BaseSys = case SystemPrompt of
                <<>> -> <<"Answer the user's question using only the provided search context.">>;
                _ -> SystemPrompt
            end,
            SysMsg = #{
                <<"role">> => <<"system">>,
                <<"content">> => <<BaseSys/binary, "\n\nContext:\n", ContextText/binary>>
            },
            ChatUrl = <<AiBaseUrl/binary, "/chat/completions">>,
            AiHeaders = case maps:get(ai_api_key, Cfg, <<>>) of
                <<>> -> [];
                Key -> [{"authorization", "Bearer " ++ binary_to_list(Key)}]
            end,
            ReqBody = #{
                <<"model">> => Model,
                <<"messages">> => [SysMsg | Messages]
            },
            case http_json_request(post, ChatUrl, AiHeaders, ReqBody, Cfg) of
                {ok, LlmResp} when is_map(LlmResp) ->
                    Answer = extract_llm_answer(LlmResp),
                    UsedModel = pick_bin(LlmResp, [<<"model">>], Model),
                    {ok, #{
                        <<"response">> => Answer,
                        <<"search_query">> => SearchQuery,
                        <<"data">> => Data,
                        <<"model">> => UsedModel,
                        <<"has_more">> => HasMore,
                        <<"next_page">> => NextPage
                    }};
                {error, _, _} = Err ->
                    Err
            end
    end.

build_context_snippets([]) ->
    <<"(no matching documents found)">>;
build_context_snippets(Data) ->
    Lines = lists:map(
        fun(Item) ->
            Filename = pick_bin(Item, [<<"filename">>, <<"file_id">>], <<"document">>),
            Text = extract_item_text(Item),
            <<"[", Filename/binary, "] ", Text/binary>>
        end,
        Data
    ),
    iolist_to_binary(lists:join(<<"\n\n">>, Lines)).

build_extractive_answer(_Query, []) ->
    <<"No relevant documents were found in the configured AI Search index.">>;
build_extractive_answer(_Query, Data) ->
    Texts = [T || Item <- Data, T <- [string:trim(extract_item_text(Item))], T =/= <<>>],
    case Texts of
        [] -> <<"Matching documents were retrieved from the AI Search index.">>;
        _ -> iolist_to_binary(lists:join(<<"\n\n">>, Texts))
    end.

extract_item_text(Item) when is_map(Item) ->
    case maps:get(<<"content">>, Item, undefined) of
        Content when is_list(Content) ->
            Parts = [
                pick_bin(Chunk, [<<"text">>], <<>>)
                || Chunk <- Content, is_map(Chunk)
            ],
            iolist_to_binary(lists:join(<<"\n">>, [P || P <- Parts, P =/= <<>>]));
        Bin when is_binary(Bin) ->
            Bin;
        _ ->
            pick_bin(Item, [<<"text">>], <<>>)
    end;
extract_item_text(_) ->
    <<>>.

%%%===================================================================
%%% Response Normalization Helpers
%%%===================================================================

normalize_http_search_response(Query, RespMap) ->
    RawItems = case maps:find(<<"data">>, RespMap) of
        {ok, D} when is_list(D) -> D;
        _ ->
            case maps:find(<<"hits">>, RespMap) of
                {ok, H} when is_list(H) -> H;
                _ -> ensure_list(maps:get(<<"results">>, RespMap, []))
            end
    end,
    Data = [normalize_hit_to_cf_item(Item, Idx) || {Idx, Item} <- lists:enumerate(RawItems)],
    SearchQuery = pick_bin(RespMap, [<<"search_query">>, <<"query">>], Query),
    HasMore = maps:get(<<"has_more">>, RespMap, false) =:= true,
    NextPage = maps:get(<<"next_page">>, RespMap, null),
    #{
        <<"search_query">> => SearchQuery,
        <<"data">> => Data,
        <<"has_more">> => HasMore,
        <<"next_page">> => NextPage
    }.

normalize_http_rag_response(Query, DefaultModel, RespMap) ->
    SearchPart = normalize_http_search_response(Query, RespMap),
    Answer = extract_llm_answer(RespMap),
    Model = pick_bin(RespMap, [<<"model">>], DefaultModel),
    SearchPart#{
        <<"response">> => Answer,
        <<"model">> => Model
    }.

extract_llm_answer(RespMap) when is_map(RespMap) ->
    case maps:get(<<"response">>, RespMap, undefined) of
        R when is_binary(R) ->
            R;
        _ ->
            case maps:get(<<"answer">>, RespMap, undefined) of
                A when is_binary(A) ->
                    A;
                _ ->
                    case maps:get(<<"choices">>, RespMap, []) of
                        [First | _] when is_map(First) ->
                            Msg = workerd_rpc_config:ensure_map(maps:get(<<"message">>, First, #{})),
                            pick_bin(Msg, [<<"content">>], pick_bin(First, [<<"text">>], <<>>));
                        _ ->
                            <<>>
                    end
            end
    end;
extract_llm_answer(_) ->
    <<>>.

normalize_generic_items(List) when is_list(List) ->
    [normalize_hit_to_cf_item(Item, Idx) || {Idx, Item} <- lists:enumerate(List)];
normalize_generic_items(_) ->
    [].

normalize_hit_to_cf_item(Item, Idx) when is_map(Item) ->
    FallbackId = <<"doc-", (integer_to_binary(Idx))/binary>>,
    FileId = pick_bin(Item, [<<"file_id">>, <<"id">>, <<"_id">>], FallbackId),
    Filename = pick_bin(Item, [<<"filename">>, <<"title">>, <<"name">>, <<"path">>], FileId),
    Score = to_number(
        pick_val(Item, [<<"score">>, <<"_rankingScore">>, <<"_score">>], 1.0),
        1.0
    ),
    Content = case maps:get(<<"content">>, Item, undefined) of
        Chunks when is_list(Chunks), Chunks =/= [] ->
            Chunks;
        TextBin when is_binary(TextBin) ->
            [#{<<"id">> => FileId, <<"type">> => <<"text">>, <<"text">> => TextBin}];
        _ ->
            Text = pick_bin(Item, [<<"text">>, <<"body">>, <<"snippet">>], <<>>),
            [#{<<"id">> => FileId, <<"type">> => <<"text">>, <<"text">> => Text}]
    end,
    Attrs = case maps:get(<<"attributes">>, Item, undefined) of
        M when is_map(M) ->
            M;
        _ ->
            maps:without(
                [<<"file_id">>, <<"id">>, <<"_id">>, <<"filename">>, <<"score">>, <<"_rankingScore">>,
                 <<"_score">>, <<"content">>, <<"text">>, <<"body">>, <<"attributes">>],
                Item
            )
    end,
    #{
        <<"file_id">> => FileId,
        <<"filename">> => Filename,
        <<"score">> => Score,
        <<"attributes">> => Attrs,
        <<"content">> => Content
    };
normalize_hit_to_cf_item(Other, Idx) ->
    FileId = <<"doc-", (integer_to_binary(Idx))/binary>>,
    #{
        <<"file_id">> => FileId,
        <<"filename">> => FileId,
        <<"score">> => 1.0,
        <<"attributes">> => #{},
        <<"content">> => [#{<<"id">> => FileId, <<"type">> => <<"text">>, <<"text">> => workerd_rpc_config:to_binary(Other)}]
    }.

extract_qdrant_points(RespMap) ->
    case maps:get(<<"result">>, RespMap, []) of
        Points when is_list(Points) ->
            Points;
        ResObj when is_map(ResObj) ->
            ensure_list(maps:get(<<"points">>, ResObj, []));
        _ ->
            []
    end.

normalize_qdrant_point(Point, Idx) when is_map(Point) ->
    Payload = workerd_rpc_config:ensure_map(maps:get(<<"payload">>, Point, #{})),
    FallbackId = <<"pt-", (integer_to_binary(Idx))/binary>>,
    FileId = pick_bin(Payload, [<<"file_id">>], pick_bin(Point, [<<"id">>], FallbackId)),
    Filename = pick_bin(Payload, [<<"filename">>, <<"title">>, <<"name">>], FileId),
    Score = to_number(maps:get(<<"score">>, Point, 1.0), 1.0),
    Text = pick_bin(Payload, [<<"text">>, <<"content">>, <<"body">>], <<>>),
    Attrs = maps:without([<<"file_id">>, <<"filename">>, <<"text">>, <<"content">>, <<"body">>], Payload),
    #{
        <<"file_id">> => FileId,
        <<"filename">> => Filename,
        <<"score">> => Score,
        <<"attributes">> => Attrs,
        <<"content">> => [#{<<"id">> => FileId, <<"type">> => <<"text">>, <<"text">> => Text}]
    };
normalize_qdrant_point(Other, Idx) ->
    normalize_hit_to_cf_item(Other, Idx).

normalize_index_doc(Payload) ->
    DocId = pick_bin(Payload, [<<"id">>, <<"file_id">>], generate_id()),
    Filename = pick_bin(Payload, [<<"filename">>, <<"title">>], DocId),
    Text = pick_bin(Payload, [<<"text">>, <<"content">>], <<>>),
    Attrs = workerd_rpc_config:ensure_map(maps:get(<<"attributes">>, Payload, #{})),
    Attrs#{
        <<"id">> => DocId,
        <<"file_id">> => DocId,
        <<"filename">> => Filename,
        <<"text">> => Text
    }.

%%%===================================================================
%%% Outbound HTTP Client (OTP httpc + json)
%%%===================================================================

http_json_request(Method, UrlBin, Headers, BodyTerm, Cfg) ->
    TimeoutMs = maps:get(timeout_ms, Cfg, ?DEFAULT_TIMEOUT_MS),
    HttpOpts = [{timeout, TimeoutMs}, {connect_timeout, min(5000, TimeoutMs)}],
    UrlStr = binary_to_list(UrlBin),
    AllHeaders = [{"accept", "application/json"} | Headers],
    Res = case Method of
        M when M =:= post; M =:= put; M =:= patch ->
            BodyBin = workerd_rpc_config:json_encode(BodyTerm),
            httpc:request(M, {UrlStr, AllHeaders, "application/json", BodyBin}, HttpOpts, [{body_format, binary}]);
        M when M =:= get; M =:= delete; M =:= head ->
            httpc:request(M, {UrlStr, AllHeaders}, HttpOpts, [{body_format, binary}])
    end,
    case Res of
        {ok, {{_, Status, _}, _RespHdrs, RespBody}} when Status >= 200, Status < 300 ->
            decode_response_body(RespBody);
        {ok, {{_, Status, ReasonPhrase}, _RespHdrs, RespBody}} ->
            ErrMsg = iolist_to_binary(io_lib:format(
                "AI Search downstream (~s) returned HTTP ~p ~s: ~s",
                [maps:get(provider, Cfg), Status, ReasonPhrase, truncate_bin(RespBody, 512)]
            )),
            {error, <<"downstream_error">>, ErrMsg};
        {error, Reason} ->
            ErrMsg = iolist_to_binary(io_lib:format(
                "AI Search downstream (~s) request failed: ~p",
                [maps:get(provider, Cfg), Reason]
            )),
            {error, <<"downstream_unreachable">>, ErrMsg}
    end.

decode_response_body(<<>>) ->
    {ok, #{}};
decode_response_body(Body) ->
    case workerd_rpc_config:json_decode(Body) of
        {ok, Decoded} ->
            {ok, Decoded};
        {error, _} ->
            {ok, #{<<"response">> => Body}}
    end.

auth_headers(_Provider, #{api_key := <<>>}) ->
    [];
auth_headers(<<"qdrant">>, #{api_key := Key}) ->
    KeyStr = binary_to_list(Key),
    [{"api-key", KeyStr}, {"authorization", "Bearer " ++ KeyStr}];
auth_headers(<<"meilisearch">>, #{api_key := Key}) ->
    [{"authorization", "Bearer " ++ binary_to_list(Key)}];
auth_headers(_, #{api_key := Key}) ->
    KeyStr = binary_to_list(Key),
    [{"authorization", "Bearer " ++ KeyStr}, {"x-api-key", KeyStr}].

instance_headers(<<>>) ->
    [];
instance_headers(Instance) ->
    [{"x-ai-search-instance", binary_to_list(Instance)}].

build_url(#{endpoint := Endpoint}, Path) ->
    <<Endpoint/binary, Path/binary>>.

ensure_http_started() ->
    _ = application:ensure_all_started(inets),
    _ = application:ensure_all_started(ssl),
    ok.

%%%===================================================================
%%% Configuration & Helpers
%%%===================================================================

resolve_config(Meta) ->
    MetaCfg = workerd_rpc_config:ensure_map(
        maps:get(<<"config">>, Meta, workerd_rpc_config:binding_config(<<"ai_search">>))
    ),
    RawEndpoint = env_or_cfg(["BINDING_AI_SEARCH_ENDPOINT"], MetaCfg, [<<"endpoint">>, <<"url">>], <<>>),
    Endpoint = string:trim(RawEndpoint, trailing, "/"),
    ApiKey = env_or_cfg(["BINDING_AI_SEARCH_API_KEY"], MetaCfg, [<<"apiKey">>, <<"api_key">>], <<>>),
    RawProvider = env_or_cfg(["BINDING_AI_SEARCH_PROVIDER"], MetaCfg, [<<"provider">>], <<"qdrant">>),
    Provider = case string:lowercase(string:trim(RawProvider)) of
        <<>> -> <<"qdrant">>;
        P -> P
    end,
    AiCfg = workerd_rpc_config:binding_config(<<"ai">>),
    RawAiBase = env_or_cfg(["BINDING_AI_BASE_URL"], AiCfg, [<<"baseUrl">>, <<"base_url">>], <<>>),
    AiBaseUrl = string:trim(RawAiBase, trailing, "/"),
    AiApiKey = env_or_cfg(["BINDING_AI_API_KEY"], AiCfg, [<<"apiKey">>, <<"api_key">>], <<>>),
    TimeoutRaw = env_or_cfg(["BINDING_AI_SEARCH_TIMEOUT_MS"], MetaCfg, [<<"timeout_ms">>, <<"timeoutMs">>], <<>>),
    TimeoutMs = max(500, workerd_rpc_config:to_integer(TimeoutRaw, ?DEFAULT_TIMEOUT_MS)),
    #{
        endpoint => Endpoint,
        api_key => ApiKey,
        provider => Provider,
        ai_base_url => AiBaseUrl,
        ai_api_key => AiApiKey,
        timeout_ms => TimeoutMs
    }.

is_configured(#{endpoint := Endpoint}) ->
    Endpoint =/= <<>>.

downstream_hint() ->
    <<"AI Search downstream is not configured. Set BINDING_AI_SEARCH_ENDPOINT "
      "(plus optional BINDING_AI_SEARCH_API_KEY and BINDING_AI_SEARCH_PROVIDER=qdrant|meilisearch|http) "
      "or configure Helm values bindings.ai_search.endpoint & bindings.ai_search.apiKeySecretRef.">>.

resolve_instance(Payload, Meta) ->
    case pick_bin(Payload, [<<"instance">>, <<"instance_name">>, <<"instanceName">>, <<"index">>], <<>>) of
        <<>> ->
            case pick_bin(Meta, [<<"instance">>, <<"instance_name">>, <<"binding_name">>], <<>>) of
                <<>> -> <<"default">>;
                V -> V
            end;
        V ->
            V
    end.

resolve_limit(Payload) ->
    Raw = pick_val(Payload, [<<"max_num_results">>, <<"maxNumResults">>, <<"limit">>, <<"top_k">>], ?DEFAULT_MAX_RESULTS),
    max(1, min(100, workerd_rpc_config:to_integer(Raw, ?DEFAULT_MAX_RESULTS))).

extract_query(Payload) ->
    string:trim(pick_bin(Payload, [<<"query">>, <<"q">>, <<"prompt">>], <<>>)).

extract_messages(Payload) ->
    case maps:get(<<"messages">>, Payload, []) of
        L when is_list(L) -> [M || M <- L, is_map(M)];
        _ -> []
    end.

extract_last_user_query(Messages) ->
    UserTexts = [
        pick_bin(M, [<<"content">>], <<>>)
        || M <- Messages,
        string:lowercase(pick_bin(M, [<<"role">>], <<>>)) =:= <<"user">>
    ],
    case lists:reverse([T || T <- UserTexts, string:trim(T) =/= <<>>]) of
        [Last | _] -> string:trim(Last);
        [] ->
            case lists:reverse(Messages) of
                [LastMsg | _] -> string:trim(pick_bin(LastMsg, [<<"content">>], <<>>));
                [] -> <<>>
            end
    end.

env_or_cfg([], Cfg, CfgKeys, Default) ->
    pick_bin(Cfg, CfgKeys, Default);
env_or_cfg([EnvKey | Rest], Cfg, CfgKeys, Default) ->
    case os:getenv(EnvKey) of
        false -> env_or_cfg(Rest, Cfg, CfgKeys, Default);
        "" -> env_or_cfg(Rest, Cfg, CfgKeys, Default);
        Val ->
            Trimmed = string:trim(list_to_binary(Val)),
            case Trimmed of
                <<>> -> env_or_cfg(Rest, Cfg, CfgKeys, Default);
                _ -> Trimmed
            end
    end.

pick_bin(Map, Keys, Default) ->
    case pick_val(Map, Keys, undefined) of
        undefined -> Default;
        null -> Default;
        <<>> -> Default;
        "" -> Default;
        Val -> workerd_rpc_config:to_binary(Val)
    end.

pick_val(_Map, [], Default) ->
    Default;
pick_val(Map, [K | Rest], Default) ->
    case maps:find(K, Map) of
        {ok, V} when V =/= undefined, V =/= null -> V;
        _ -> pick_val(Map, Rest, Default)
    end.

ensure_list(L) when is_list(L) -> L;
ensure_list(_) -> [].

to_number(N, _Default) when is_integer(N); is_float(N) ->
    N;
to_number(Bin, Default) when is_binary(Bin) ->
    S = string:trim(binary_to_list(Bin)),
    try list_to_float(S)
    catch _:_ ->
        try list_to_integer(S)
        catch _:_ -> Default
        end
    end;
to_number(_, Default) ->
    Default.

encode_path_segment(Bin) ->
    uri_string:quote(workerd_rpc_config:to_binary(Bin)).

truncate_bin(Bin, Max) when byte_size(Bin) > Max ->
    <<Prefix:Max/binary, _/binary>> = Bin,
    <<Prefix/binary, "...">>;
truncate_bin(Bin, _Max) ->
    Bin.

generate_id() ->
    Hex = binary:encode_hex(crypto:strong_rand_bytes(8), lowercase),
    <<"doc-", Hex/binary>>.

ensure_stats_table() ->
    case ets:whereis(?STATS_TAB) of
        undefined ->
            try ets:new(?STATS_TAB, [named_table, public, set, {read_concurrency, true}])
            catch error:badarg -> ok
            end;
        _ ->
            ok
    end.

record_instance(Instance) when is_binary(Instance), Instance =/= <<>> ->
    ensure_stats_table(),
    ets:insert(?STATS_TAB, {{instance, Instance}, erlang:system_time(millisecond)}),
    ok;
record_instance(_) ->
    ok.

observed_instance_count() ->
    case ets:whereis(?STATS_TAB) of
        undefined -> 0;
        _ -> ets:info(?STATS_TAB, size)
    end.
