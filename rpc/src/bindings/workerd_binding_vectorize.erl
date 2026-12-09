-module(workerd_binding_vectorize).
-behaviour(workerd_native_binding).

%% Cloudflare Vectorize native binding plugin (docs/BINDINGS_MATRIX.md §2.12).
%%
%% Downstream-backed connector: translates Cloudflare Vectorize operations
%% (insert, upsert, query, queryById, getByIds, deleteByIds, describe,
%% index & metadata-index management) into real outbound HTTP calls against:
%%   - Qdrant REST API (`BINDING_VECTORIZE_PROVIDER=qdrant`, default)
%%   - Generic HTTP vector service (`BINDING_VECTORIZE_PROVIDER=http`)
%%
%% Returns `{error, <<"downstream_not_configured">>, ...}` (HTTP 412) whenever
%% `BINDING_VECTORIZE_ENDPOINT` (or `BINDINGS_CONFIG_JSON.vectorize.endpoint`)
%% is unset.

-export([
    info/0,
    init/1,
    handle_rpc/3,
    stats/0
]).

-define(DEFAULT_TIMEOUT_MS, 15000).
-define(DOWNSTREAM_HINT,
    <<"Set bindings.vectorize.endpoint (env BINDING_VECTORIZE_ENDPOINT), "
      "bindings.vectorize.provider (BINDING_VECTORIZE_PROVIDER=qdrant|http), "
      "and optional BINDING_VECTORIZE_API_KEY">>).

%%%===================================================================
%%% workerd_native_binding Callbacks
%%%===================================================================

info() ->
    Cfg = resolve_config(#{}),
    #{
        key => <<"vectorize">>,
        name => <<"Vectorize">>,
        wrangler_types => [<<"vectorize">>],
        category => <<"AI & Data">>,
        description => <<"Vector database for semantic search supporting cosine, euclidean, dot-product, and metadata filters">>,
        toml_block => <<"[[vectorize]]">>,
        docs_url => <<"https://developers.cloudflare.com/vectorize/reference/client-api/">>,
        default_enabled => true,
        backend => maps:get(provider, Cfg),
        requires_downstream => true,
        downstream_configured => maps:get(configured, Cfg),
        downstream_provider => maps:get(provider, Cfg),
        downstream_hint => ?DOWNSTREAM_HINT,
        methods => [
            <<"create_index">>,
            <<"delete_index">>,
            <<"list_indexes">>,
            <<"describe">>,
            <<"insert">>,
            <<"upsert">>,
            <<"query">>,
            <<"query_by_id">>,
            <<"get_by_ids">>,
            <<"delete_by_ids">>,
            <<"create_metadata_index">>,
            <<"list_metadata_indexes">>,
            <<"delete_metadata_index">>
        ]
    }.

init(_Config) ->
    _ = application:ensure_all_started(inets),
    _ = application:ensure_all_started(ssl),
    ok.

stats() ->
    Cfg = resolve_config(#{}),
    #{
        <<"requires_downstream">> => true,
        <<"downstream_configured">> => maps:get(configured, Cfg),
        <<"downstream_provider">> => maps:get(provider, Cfg),
        <<"downstream_hint">> => ?DOWNSTREAM_HINT
    }.

handle_rpc(Op, Payload, Meta) ->
    Cfg = resolve_config(Meta),
    case maps:get(configured, Cfg) of
        false ->
            {error, <<"downstream_not_configured">>,
             <<"Vectorize downstream service is not configured. ", (?DOWNSTREAM_HINT)/binary>>};
        true ->
            _ = application:ensure_all_started(inets),
            _ = application:ensure_all_started(ssl),
            Index = resolve_index(Payload, Meta),
            Provider = maps:get(provider, Cfg),
            dispatch_provider(Provider, Op, Index, Payload, Cfg)
    end.

%%%===================================================================
%%% Provider Dispatch
%%%===================================================================

dispatch_provider(<<"qdrant">>, Op, Index, Payload, Cfg) ->
    qdrant_op(Op, Index, Payload, Cfg);
dispatch_provider(<<"http">>, Op, Index, Payload, Cfg) ->
    http_op(Op, Index, Payload, Cfg);
dispatch_provider(Other, _Op, _Index, _Payload, _Cfg) ->
    {error, <<"unsupported_provider">>,
     <<"Unsupported Vectorize provider '", Other/binary, "'. Supported providers: qdrant, http">>}.

%%%===================================================================
%%% Qdrant REST API Translator
%%%===================================================================

qdrant_op(<<"list_indexes">>, _Index, _Payload, Cfg) ->
    case http_json_req(get, <<"/collections">>, undefined, Cfg) of
        {ok, #{<<"result">> := #{<<"collections">> := Cols}}} when is_list(Cols) ->
            Indexes = [
                #{<<"name">> => workerd_rpc_config:to_binary(maps:get(<<"name">>, C, <<>>))}
                || C <- Cols, is_map(C)
            ],
            {ok, #{<<"indexes">> => Indexes}};
        {ok, Resp} ->
            {ok, #{<<"indexes">> => maps:get(<<"collections">>, Resp, [])}};
        {error, _, _} = Err ->
            Err
    end;

qdrant_op(<<"create_index">>, Index, Payload, Cfg) ->
    Dims = workerd_rpc_config:to_integer(
        pick_val(Payload, [<<"dimensions">>, <<"dimension">>, <<"size">>], 768),
        768
    ),
    Metric = normalize_metric(pick_bin(Payload, [<<"metric">>, <<"distance">>], <<"cosine">>)),
    QdrantDist = metric_to_qdrant_distance(Metric),
    Body = #{
        <<"vectors">> => #{
            <<"size">> => Dims,
            <<"distance">> => QdrantDist
        }
    },
    Path = <<"/collections/", (url_enc(Index))/binary>>,
    case http_json_req(put, Path, Body, Cfg) of
        {ok, _} ->
            {ok, #{
                <<"name">> => Index,
                <<"dimensions">> => Dims,
                <<"metric">> => Metric,
                <<"created">> => true,
                <<"config">> => #{
                    <<"dimensions">> => Dims,
                    <<"metric">> => Metric
                }
            }};
        {error, _, _} = Err ->
            Err
    end;

qdrant_op(<<"delete_index">>, Index, _Payload, Cfg) ->
    Path = <<"/collections/", (url_enc(Index))/binary>>,
    case http_json_req(delete, Path, undefined, Cfg) of
        {ok, _} ->
            {ok, #{<<"name">> => Index, <<"deleted">> => true}};
        {error, _, _} = Err ->
            Err
    end;

qdrant_op(<<"describe">>, Index, _Payload, Cfg) ->
    Path = <<"/collections/", (url_enc(Index))/binary>>,
    case http_json_req(get, Path, undefined, Cfg) of
        {ok, Resp} ->
            Result = workerd_rpc_config:ensure_map(maps:get(<<"result">>, Resp, Resp)),
            CfgObj = workerd_rpc_config:ensure_map(maps:get(<<"config">>, Result, #{})),
            Params = workerd_rpc_config:ensure_map(maps:get(<<"params">>, CfgObj, #{})),
            VecCfg = workerd_rpc_config:ensure_map(maps:get(<<"vectors">>, Params, #{})),
            Dims = workerd_rpc_config:to_integer(maps:get(<<"size">>, VecCfg, 0), 0),
            Metric = qdrant_distance_to_metric(maps:get(<<"distance">>, VecCfg, <<"Cosine">>)),
            PointsCount = workerd_rpc_config:to_integer(
                maps:get(<<"points_count">>, Result,
                    maps:get(<<"vectors_count">>, Result, 0)),
                0
            ),
            Status = workerd_rpc_config:to_binary(maps:get(<<"status">>, Result, <<"green">>)),
            {ok, #{
                <<"name">> => Index,
                <<"dimensions">> => Dims,
                <<"vectorCount">> => PointsCount,
                <<"vectorsCount">> => PointsCount,
                <<"config">> => #{
                    <<"dimensions">> => Dims,
                    <<"metric">> => Metric
                },
                <<"processedUpToMutation">> => <<>>,
                <<"processedUpToDatetime">> => 0,
                <<"status">> => Status,
                <<"provider">> => <<"qdrant">>
            }};
        {error, _, _} = Err ->
            Err
    end;

qdrant_op(Op, Index, Payload, Cfg) when Op =:= <<"insert">>; Op =:= <<"upsert">> ->
    Vectors = maps:get(<<"vectors">>, Payload, []),
    case is_list(Vectors) of
        false ->
            {error, <<"invalid_argument">>, <<"vectors must be a JSON array">>};
        true ->
            case validate_and_build_qdrant_points(Vectors) of
                {error, _, _} = Err ->
                    Err;
                {ok, Points, Ids} ->
                    Path = <<"/collections/", (url_enc(Index))/binary, "/points?wait=true">>,
                    case http_json_req(put, Path, #{<<"points">> => Points}, Cfg) of
                        {ok, Resp} ->
                            MutId = extract_qdrant_mutation_id(Resp),
                            {ok, #{
                                <<"mutationId">> => MutId,
                                <<"ids">> => Ids,
                                <<"count">> => length(Ids)
                            }};
                        {error, _, _} = Err ->
                            Err
                    end
            end
    end;

qdrant_op(<<"query">>, Index, Payload, Cfg) ->
    Vector = maps:get(<<"vector">>, Payload, undefined),
    case is_list(Vector) andalso Vector =/= [] of
        false ->
            {error, <<"invalid_argument">>, <<"query requires a non-empty numeric vector array">>};
        true ->
            qdrant_search(Index, Vector, Payload, Cfg)
    end;

qdrant_op(<<"query_by_id">>, Index, Payload, Cfg) ->
    Id = pick_val(Payload, [<<"id">>, <<"vectorId">>, <<"vector_id">>], undefined),
    case Id of
        undefined ->
            {error, <<"invalid_argument">>, <<"query_by_id requires an id">>};
        _ ->
            Path = <<"/collections/", (url_enc(Index))/binary, "/points">>,
            LookupBody = #{
                <<"ids">> => [Id],
                <<"with_vector">> => true,
                <<"with_payload">> => false
            },
            case http_json_req(post, Path, LookupBody, Cfg) of
                {ok, Resp} ->
                    Items = extract_qdrant_list(Resp),
                    case Items of
                        [First | _] when is_map(First) ->
                            case maps:get(<<"vector">>, First, undefined) of
                                Vec when is_list(Vec), Vec =/= [] ->
                                    qdrant_search(Index, Vec, Payload, Cfg);
                                _ ->
                                    {error, <<"not_found">>,
                                     <<"Vector '", (workerd_rpc_config:to_binary(Id))/binary, "' has no stored vector values">>}
                            end;
                        _ ->
                            {error, <<"not_found">>,
                             <<"Vector '", (workerd_rpc_config:to_binary(Id))/binary, "' not found in index '", Index/binary, "'">>}
                    end;
                {error, _, _} = Err ->
                    Err
            end
    end;

qdrant_op(<<"get_by_ids">>, Index, Payload, Cfg) ->
    Ids = maps:get(<<"ids">>, Payload, []),
    case is_list(Ids) of
        false ->
            {error, <<"invalid_argument">>, <<"ids must be a JSON array">>};
        true when Ids =:= [] ->
            {ok, #{<<"vectors">> => []}};
        true ->
            Path = <<"/collections/", (url_enc(Index))/binary, "/points">>,
            Body = #{
                <<"ids">> => Ids,
                <<"with_payload">> => true,
                <<"with_vector">> => true
            },
            case http_json_req(post, Path, Body, Cfg) of
                {ok, Resp} ->
                    Items = extract_qdrant_list(Resp),
                    Vectors = [qdrant_point_to_vector(P) || P <- Items, is_map(P)],
                    {ok, #{<<"vectors">> => Vectors}};
                {error, _, _} = Err ->
                    Err
            end
    end;

qdrant_op(<<"delete_by_ids">>, Index, Payload, Cfg) ->
    Ids = maps:get(<<"ids">>, Payload, []),
    case is_list(Ids) of
        false ->
            {error, <<"invalid_argument">>, <<"ids must be a JSON array">>};
        true ->
            Path = <<"/collections/", (url_enc(Index))/binary, "/points/delete?wait=true">>,
            case http_json_req(post, Path, #{<<"points">> => Ids}, Cfg) of
                {ok, Resp} ->
                    MutId = extract_qdrant_mutation_id(Resp),
                    {ok, #{
                        <<"mutationId">> => MutId,
                        <<"ids">> => [workerd_rpc_config:to_binary(I) || I <- Ids],
                        <<"count">> => length(Ids)
                    }};
                {error, _, _} = Err ->
                    Err
            end
    end;

qdrant_op(<<"create_metadata_index">>, Index, Payload, Cfg) ->
    PropName = pick_bin(Payload, [<<"propertyName">>, <<"property_name">>, <<"field_name">>], <<>>),
    case PropName of
        <<>> ->
            {error, <<"invalid_argument">>, <<"create_metadata_index requires propertyName">>};
        _ ->
            Type = string:lowercase(pick_bin(Payload, [<<"type">>, <<"indexType">>, <<"index_type">>], <<"string">>)),
            FieldSchema = cf_meta_type_to_qdrant(Type),
            Path = <<"/collections/", (url_enc(Index))/binary, "/index?wait=true">>,
            Body = #{
                <<"field_name">> => PropName,
                <<"field_schema">> => FieldSchema
            },
            case http_json_req(put, Path, Body, Cfg) of
                {ok, Resp} ->
                    MutId = extract_qdrant_mutation_id(Resp),
                    {ok, #{
                        <<"mutationId">> => MutId,
                        <<"propertyName">> => PropName,
                        <<"indexType">> => Type
                    }};
                {error, _, _} = Err ->
                    Err
            end
    end;

qdrant_op(<<"list_metadata_indexes">>, Index, _Payload, Cfg) ->
    Path = <<"/collections/", (url_enc(Index))/binary>>,
    case http_json_req(get, Path, undefined, Cfg) of
        {ok, Resp} ->
            Result = workerd_rpc_config:ensure_map(maps:get(<<"result">>, Resp, Resp)),
            Schema = workerd_rpc_config:ensure_map(maps:get(<<"payload_schema">>, Result, #{})),
            Indexes = lists:sort(
                fun(A, B) -> maps:get(<<"propertyName">>, A) =< maps:get(<<"propertyName">>, B) end,
                maps:fold(
                    fun(FieldName, FieldInfo, Acc) ->
                        InfoMap = workerd_rpc_config:ensure_map(FieldInfo),
                        DT = workerd_rpc_config:to_binary(maps:get(<<"data_type">>, InfoMap, <<"keyword">>)),
                        [#{
                            <<"propertyName">> => workerd_rpc_config:to_binary(FieldName),
                            <<"indexType">> => qdrant_meta_type_to_cf(DT)
                        } | Acc]
                    end,
                    [],
                    Schema
                )
            ),
            {ok, #{<<"metadataIndexes">> => Indexes}};
        {error, _, _} = Err ->
            Err
    end;

qdrant_op(<<"delete_metadata_index">>, Index, Payload, Cfg) ->
    PropName = pick_bin(Payload, [<<"propertyName">>, <<"property_name">>, <<"field_name">>], <<>>),
    case PropName of
        <<>> ->
            {error, <<"invalid_argument">>, <<"delete_metadata_index requires propertyName">>};
        _ ->
            Path = <<"/collections/", (url_enc(Index))/binary, "/index/", (url_enc(PropName))/binary, "?wait=true">>,
            case http_json_req(delete, Path, undefined, Cfg) of
                {ok, Resp} ->
                    MutId = extract_qdrant_mutation_id(Resp),
                    {ok, #{
                        <<"mutationId">> => MutId,
                        <<"propertyName">> => PropName,
                        <<"deleted">> => true
                    }};
                {error, _, _} = Err ->
                    Err
            end
    end;

qdrant_op(Op, _Index, _Payload, _Cfg) ->
    {error, <<"unsupported_op">>, <<"Vectorize does not support operation '", Op/binary, "'">>}.

qdrant_search(Index, Vector, Payload, Cfg) ->
    TopK = max(1, workerd_rpc_config:to_integer(
        pick_val(Payload, [<<"topK">>, <<"top_k">>, <<"limit">>], 5),
        5
    )),
    ReturnValues = parse_return_values(Payload),
    ReturnMeta = parse_return_metadata(Payload),
    Namespace = pick_bin(Payload, [<<"namespace">>], <<>>),
    Filter = maps:get(<<"filter">>, Payload, undefined),
    QdrantFilter = build_qdrant_filter(Namespace, Filter),
    WithPayload = ReturnMeta =/= <<"none">> orelse Namespace =/= <<>>,
    Body0 = #{
        <<"vector">> => Vector,
        <<"limit">> => TopK,
        <<"with_payload">> => WithPayload,
        <<"with_vector">> => ReturnValues
    },
    Body = case QdrantFilter of
        undefined -> Body0;
        F -> Body0#{<<"filter">> => F}
    end,
    Path = <<"/collections/", (url_enc(Index))/binary, "/points/search">>,
    case http_json_req(post, Path, Body, Cfg) of
        {ok, Resp} ->
            Items = extract_qdrant_list(Resp),
            Matches = [
                qdrant_scored_point_to_match(Item, ReturnValues, ReturnMeta)
                || Item <- Items, is_map(Item)
            ],
            {ok, #{
                <<"count">> => length(Matches),
                <<"matches">> => Matches
            }};
        {error, _, _} = Err ->
            Err
    end.

%%%===================================================================
%%% Generic HTTP Vector Service Translator
%%%===================================================================

http_op(<<"list_indexes">>, _Index, _Payload, Cfg) ->
    unwrap_http_result(http_json_req(get, <<"/indexes">>, undefined, Cfg));

http_op(<<"create_index">>, Index, Payload, Cfg) ->
    Body = Payload#{<<"name">> => Index},
    unwrap_http_result(http_json_req(post, <<"/indexes">>, Body, Cfg));

http_op(<<"delete_index">>, Index, _Payload, Cfg) ->
    Path = <<"/indexes/", (url_enc(Index))/binary>>,
    unwrap_http_result(http_json_req(delete, Path, undefined, Cfg));

http_op(<<"describe">>, Index, _Payload, Cfg) ->
    Path = <<"/indexes/", (url_enc(Index))/binary>>,
    unwrap_http_result(http_json_req(get, Path, undefined, Cfg));

http_op(<<"insert">>, Index, Payload, Cfg) ->
    Path = <<"/indexes/", (url_enc(Index))/binary, "/insert">>,
    unwrap_http_result(http_json_req(post, Path, Payload, Cfg));

http_op(<<"upsert">>, Index, Payload, Cfg) ->
    Path = <<"/indexes/", (url_enc(Index))/binary, "/upsert">>,
    unwrap_http_result(http_json_req(post, Path, Payload, Cfg));

http_op(<<"query">>, Index, Payload, Cfg) ->
    Path = <<"/indexes/", (url_enc(Index))/binary, "/query">>,
    unwrap_http_result(http_json_req(post, Path, Payload, Cfg));

http_op(<<"query_by_id">>, Index, Payload, Cfg) ->
    Path = <<"/indexes/", (url_enc(Index))/binary, "/query_by_id">>,
    unwrap_http_result(http_json_req(post, Path, Payload, Cfg));

http_op(<<"get_by_ids">>, Index, Payload, Cfg) ->
    Path = <<"/indexes/", (url_enc(Index))/binary, "/get_by_ids">>,
    case unwrap_http_result(http_json_req(post, Path, Payload, Cfg)) of
        {ok, List} when is_list(List) ->
            {ok, #{<<"vectors">> => List}};
        Other ->
            Other
    end;

http_op(<<"delete_by_ids">>, Index, Payload, Cfg) ->
    Path = <<"/indexes/", (url_enc(Index))/binary, "/delete_by_ids">>,
    unwrap_http_result(http_json_req(post, Path, Payload, Cfg));

http_op(<<"create_metadata_index">>, Index, Payload, Cfg) ->
    Path = <<"/indexes/", (url_enc(Index))/binary, "/metadata_indexes">>,
    unwrap_http_result(http_json_req(post, Path, Payload, Cfg));

http_op(<<"list_metadata_indexes">>, Index, _Payload, Cfg) ->
    Path = <<"/indexes/", (url_enc(Index))/binary, "/metadata_indexes">>,
    unwrap_http_result(http_json_req(get, Path, undefined, Cfg));

http_op(<<"delete_metadata_index">>, Index, Payload, Cfg) ->
    PropName = pick_bin(Payload, [<<"propertyName">>, <<"property_name">>, <<"field_name">>], <<>>),
    case PropName of
        <<>> ->
            {error, <<"invalid_argument">>, <<"delete_metadata_index requires propertyName">>};
        _ ->
            Path = <<"/indexes/", (url_enc(Index))/binary, "/metadata_indexes/", (url_enc(PropName))/binary>>,
            unwrap_http_result(http_json_req(delete, Path, undefined, Cfg))
    end;

http_op(Op, _Index, _Payload, _Cfg) ->
    {error, <<"unsupported_op">>, <<"Vectorize does not support operation '", Op/binary, "'">>}.

unwrap_http_result({error, _, _} = Err) ->
    Err;
unwrap_http_result({ok, #{<<"ok">> := false} = Resp}) ->
    ErrObj = workerd_rpc_config:ensure_map(maps:get(<<"error">>, Resp, #{})),
    Code = workerd_rpc_config:to_binary(maps:get(<<"code">>, ErrObj, <<"downstream_error">>)),
    Msg = workerd_rpc_config:to_binary(maps:get(<<"message">>, ErrObj, <<"Downstream vector service error">>)),
    {error, Code, Msg};
unwrap_http_result({ok, #{<<"result">> := Result}}) ->
    {ok, Result};
unwrap_http_result({ok, Direct}) ->
    {ok, Direct}.

%%%===================================================================
%%% Outbound HTTP Client (httpc)
%%%===================================================================

http_json_req(Method, Path, BodyTerm, #{endpoint := Endpoint, provider := Provider, api_key := ApiKey, timeout_ms := TimeoutMs}) ->
    Url = binary_to_list(<<Endpoint/binary, Path/binary>>),
    Headers = build_auth_headers(Provider, ApiKey),
    Req = case Method of
        M when M =:= get; M =:= delete ->
            {Url, Headers};
        _ ->
            BodyBin = case BodyTerm of
                undefined -> <<"{}">>;
                _ -> workerd_rpc_config:json_encode(BodyTerm)
            end,
            {Url, Headers, "application/json", BodyBin}
    end,
    HttpOpts = [{timeout, TimeoutMs}, {connect_timeout, min(TimeoutMs, 5000)}],
    case httpc:request(Method, Req, HttpOpts, [{body_format, binary}]) of
        {ok, {{_Vsn, Status, _Reason}, _RespHeaders, RespBody}} when Status >= 200, Status < 300 ->
            case RespBody of
                <<>> ->
                    {ok, #{}};
                _ ->
                    case workerd_rpc_config:json_decode(RespBody) of
                        {ok, Decoded} ->
                            {ok, Decoded};
                        {error, _} ->
                            {ok, #{<<"raw">> => RespBody}}
                    end
            end;
        {ok, {{_Vsn, 404, _Reason}, _RespHeaders, RespBody}} ->
            {error, <<"not_found">>, format_downstream_error(Provider, 404, RespBody)};
        {ok, {{_Vsn, Status, _Reason}, _RespHeaders, RespBody}} when Status =:= 401; Status =:= 403 ->
            {error, <<"downstream_auth_error">>, format_downstream_error(Provider, Status, RespBody)};
        {ok, {{_Vsn, Status, _Reason}, _RespHeaders, RespBody}} ->
            {error, <<"downstream_http_error">>, format_downstream_error(Provider, Status, RespBody)};
        {error, Reason} ->
            Msg = iolist_to_binary(io_lib:format("Vectorize downstream (~s) request to ~s failed: ~p", [Provider, Url, Reason])),
            {error, <<"downstream_unreachable">>, Msg}
    end.

build_auth_headers(_Provider, <<>>) ->
    [{"accept", "application/json"}];
build_auth_headers(<<"qdrant">>, ApiKey) ->
    [
        {"accept", "application/json"},
        {"api-key", binary_to_list(ApiKey)}
    ];
build_auth_headers(_Provider, ApiKey) ->
    KeyStr = binary_to_list(ApiKey),
    [
        {"accept", "application/json"},
        {"authorization", "Bearer " ++ KeyStr},
        {"x-api-key", KeyStr}
    ].

format_downstream_error(Provider, Status, RespBody) ->
    Detail = case workerd_rpc_config:json_decode(RespBody) of
        {ok, #{<<"status">> := #{<<"error">> := E}}} ->
            workerd_rpc_config:to_binary(E);
        {ok, #{<<"error">> := #{<<"message">> := M}}} ->
            workerd_rpc_config:to_binary(M);
        {ok, #{<<"error">> := E}} when is_binary(E) ->
            E;
        {ok, #{<<"message">> := M}} when is_binary(M) ->
            M;
        _ ->
            RespBody
    end,
    iolist_to_binary(io_lib:format("Vectorize ~s HTTP ~p: ~s", [Provider, Status, Detail])).

%%%===================================================================
%%% Qdrant Data Mapping Helpers
%%%===================================================================

validate_and_build_qdrant_points(Vectors) ->
    validate_and_build_qdrant_points(Vectors, [], []).

validate_and_build_qdrant_points([], PointsAcc, IdsAcc) ->
    {ok, lists:reverse(PointsAcc), lists:reverse(IdsAcc)};
validate_and_build_qdrant_points([Vec | Rest], PointsAcc, IdsAcc) when is_map(Vec) ->
    Id = maps:get(<<"id">>, Vec, undefined),
    Values = maps:get(<<"values">>, Vec, undefined),
    case {Id, is_list(Values) andalso Values =/= []} of
        {undefined, _} ->
            {error, <<"invalid_argument">>, <<"Each vector must include an id">>};
        {_, false} ->
            {error, <<"invalid_argument">>, <<"Each vector must include a non-empty values array">>};
        {_, true} ->
            Meta0 = workerd_rpc_config:ensure_map(maps:get(<<"metadata">>, Vec, #{})),
            Ns = pick_bin(Vec, [<<"namespace">>], <<>>),
            QPayload = case Ns of
                <<>> -> Meta0;
                _ -> Meta0#{<<"__vectorize_namespace">> => Ns}
            end,
            Point = #{
                <<"id">> => Id,
                <<"vector">> => Values,
                <<"payload">> => QPayload
            },
            IdBin = workerd_rpc_config:to_binary(Id),
            validate_and_build_qdrant_points(Rest, [Point | PointsAcc], [IdBin | IdsAcc])
    end;
validate_and_build_qdrant_points(_, _PointsAcc, _IdsAcc) ->
    {error, <<"invalid_argument">>, <<"Each vector entry must be a JSON object">>}.

qdrant_point_to_vector(Point) ->
    Id = workerd_rpc_config:to_binary(maps:get(<<"id">>, Point, <<>>)),
    Values = case maps:get(<<"vector">>, Point, []) of
        L when is_list(L) -> L;
        _ -> []
    end,
    Payload = workerd_rpc_config:ensure_map(maps:get(<<"payload">>, Point, #{})),
    {Ns, CleanMeta} = split_namespace_from_payload(Payload),
    Base0 = #{
        <<"id">> => Id,
        <<"values">> => Values
    },
    Base1 = case Ns of
        <<>> -> Base0;
        _ -> Base0#{<<"namespace">> => Ns}
    end,
    case map_size(CleanMeta) of
        0 -> Base1;
        _ -> Base1#{<<"metadata">> => CleanMeta}
    end.

qdrant_scored_point_to_match(Point, ReturnValues, ReturnMeta) ->
    Id = workerd_rpc_config:to_binary(maps:get(<<"id">>, Point, <<>>)),
    Score = maps:get(<<"score">>, Point, 0.0),
    Payload = workerd_rpc_config:ensure_map(maps:get(<<"payload">>, Point, #{})),
    {Ns, CleanMeta} = split_namespace_from_payload(Payload),
    M0 = #{
        <<"id">> => Id,
        <<"score">> => Score
    },
    M1 = case Ns of
        <<>> -> M0;
        _ -> M0#{<<"namespace">> => Ns}
    end,
    M2 = case ReturnValues of
        true ->
            case maps:get(<<"vector">>, Point, undefined) of
                Vec when is_list(Vec) -> M1#{<<"values">> => Vec};
                _ -> M1
            end;
        false ->
            M1
    end,
    case ReturnMeta of
        <<"none">> ->
            M2;
        _ ->
            case map_size(CleanMeta) of
                0 -> M2;
                _ -> M2#{<<"metadata">> => CleanMeta}
            end
    end.

split_namespace_from_payload(Payload) ->
    case maps:take(<<"__vectorize_namespace">>, Payload) of
        {Ns, Rest} when Ns =/= undefined, Ns =/= null ->
            {workerd_rpc_config:to_binary(Ns), Rest};
        _ ->
            {<<>>, Payload}
    end.

build_qdrant_filter(Namespace, Filter) ->
    NsConds = case Namespace of
        <<>> -> [];
        _ -> [#{<<"key">> => <<"__vectorize_namespace">>, <<"match">> => #{<<"value">> => Namespace}}]
    end,
    {MustConds, MustNotConds} = case Filter of
        F when is_map(F), map_size(F) > 0 ->
            translate_cf_filter(F);
        _ ->
            {[], []}
    end,
    AllMust = NsConds ++ MustConds,
    case {AllMust, MustNotConds} of
        {[], []} ->
            undefined;
        {Must, []} ->
            #{<<"must">> => Must};
        {[], MustNot} ->
            #{<<"must_not">> => MustNot};
        {Must, MustNot} ->
            #{<<"must">> => Must, <<"must_not">> => MustNot}
    end.

translate_cf_filter(FilterMap) ->
    maps:fold(
        fun(Field, Cond, {MustAcc, MustNotAcc}) ->
            FieldBin = workerd_rpc_config:to_binary(Field),
            case Cond of
                OpMap when is_map(OpMap) ->
                    translate_cf_ops(FieldBin, OpMap, MustAcc, MustNotAcc);
                Scalar ->
                    {MustAcc ++ [#{<<"key">> => FieldBin, <<"match">> => #{<<"value">> => Scalar}}], MustNotAcc}
            end
        end,
        {[], []},
        FilterMap
    ).

translate_cf_ops(FieldBin, OpMap, MustAcc0, MustNotAcc0) ->
    maps:fold(
        fun(Op, Val, {M, MN}) ->
            case workerd_rpc_config:to_binary(Op) of
                <<"$eq">> ->
                    {M ++ [#{<<"key">> => FieldBin, <<"match">> => #{<<"value">> => Val}}], MN};
                <<"$ne">> ->
                    {M, MN ++ [#{<<"key">> => FieldBin, <<"match">> => #{<<"value">> => Val}}]};
                <<"$in">> when is_list(Val) ->
                    {M ++ [#{<<"key">> => FieldBin, <<"match">> => #{<<"any">> => Val}}], MN};
                <<"$nin">> when is_list(Val) ->
                    {M, MN ++ [#{<<"key">> => FieldBin, <<"match">> => #{<<"any">> => Val}}]};
                <<"$lt">> ->
                    {M ++ [#{<<"key">> => FieldBin, <<"range">> => #{<<"lt">> => Val}}], MN};
                <<"$lte">> ->
                    {M ++ [#{<<"key">> => FieldBin, <<"range">> => #{<<"lte">> => Val}}], MN};
                <<"$gt">> ->
                    {M ++ [#{<<"key">> => FieldBin, <<"range">> => #{<<"gt">> => Val}}], MN};
                <<"$gte">> ->
                    {M ++ [#{<<"key">> => FieldBin, <<"range">> => #{<<"gte">> => Val}}], MN};
                _ ->
                    {M, MN}
            end
        end,
        {MustAcc0, MustNotAcc0},
        OpMap
    ).

extract_qdrant_list(#{<<"result">> := List}) when is_list(List) -> List;
extract_qdrant_list(List) when is_list(List) -> List;
extract_qdrant_list(_) -> [].

extract_qdrant_mutation_id(#{<<"result">> := #{<<"operation_id">> := OpId}}) ->
    workerd_rpc_config:to_binary(OpId);
extract_qdrant_mutation_id(#{<<"mutationId">> := MutId}) ->
    workerd_rpc_config:to_binary(MutId);
extract_qdrant_mutation_id(_) ->
    iolist_to_binary(io_lib:format("mut-~B", [erlang:unique_integer([positive, monotonic])])).

normalize_metric(M) ->
    case string:lowercase(string:trim(M)) of
        <<"euclidean">> -> <<"euclidean">>;
        <<"euclid">> -> <<"euclidean">>;
        <<"dot-product">> -> <<"dot-product">>;
        <<"dot">> -> <<"dot-product">>;
        _ -> <<"cosine">>
    end.

metric_to_qdrant_distance(<<"euclidean">>) -> <<"Euclid">>;
metric_to_qdrant_distance(<<"dot-product">>) -> <<"Dot">>;
metric_to_qdrant_distance(_) -> <<"Cosine">>.

qdrant_distance_to_metric(D) ->
    case string:lowercase(workerd_rpc_config:to_binary(D)) of
        <<"euclid">> -> <<"euclidean">>;
        <<"euclidean">> -> <<"euclidean">>;
        <<"dot">> -> <<"dot-product">>;
        <<"dot-product">> -> <<"dot-product">>;
        <<"manhattan">> -> <<"manhattan">>;
        _ -> <<"cosine">>
    end.

cf_meta_type_to_qdrant(<<"number">>) -> <<"float">>;
cf_meta_type_to_qdrant(<<"boolean">>) -> <<"bool">>;
cf_meta_type_to_qdrant(_) -> <<"keyword">>.

qdrant_meta_type_to_cf(DT) ->
    case string:lowercase(DT) of
        <<"float">> -> <<"number">>;
        <<"integer">> -> <<"number">>;
        <<"bool">> -> <<"boolean">>;
        _ -> <<"string">>
    end.

parse_return_values(Payload) ->
    case pick_val(Payload, [<<"returnValues">>, <<"return_values">>], false) of
        true -> true;
        <<"true">> -> true;
        _ -> false
    end.

parse_return_metadata(Payload) ->
    case pick_val(Payload, [<<"returnMetadata">>, <<"return_metadata">>], <<"none">>) of
        true -> <<"all">>;
        false -> <<"none">>;
        V ->
            case string:lowercase(workerd_rpc_config:to_binary(V)) of
                <<"all">> -> <<"all">>;
                <<"indexed">> -> <<"indexed">>;
                <<"true">> -> <<"all">>;
                _ -> <<"none">>
            end
    end.

%%%===================================================================
%%% Config & Generic Helpers
%%%===================================================================

resolve_config(Meta) ->
    MetaCfg = case is_map(Meta) of
        true ->
            case maps:get(<<"config">>, Meta, undefined) of
                M when is_map(M), map_size(M) > 0 -> M;
                _ -> workerd_rpc_config:binding_config(<<"vectorize">>)
            end;
        false ->
            workerd_rpc_config:binding_config(<<"vectorize">>)
    end,
    Endpoint0 = pick_env_or_cfg(
        "BINDING_VECTORIZE_ENDPOINT",
        MetaCfg,
        [<<"endpoint">>, <<"url">>],
        <<>>
    ),
    Endpoint = string:trim(Endpoint0, trailing, "/"),
    ApiKey = pick_env_or_cfg(
        "BINDING_VECTORIZE_API_KEY",
        MetaCfg,
        [<<"apiKey">>, <<"api_key">>, <<"token">>],
        <<>>
    ),
    Provider0 = pick_env_or_cfg(
        "BINDING_VECTORIZE_PROVIDER",
        MetaCfg,
        [<<"provider">>],
        <<"qdrant">>
    ),
    Provider = case string:lowercase(string:trim(Provider0)) of
        <<>> -> <<"qdrant">>;
        P -> P
    end,
    TimeoutMs = max(500, workerd_rpc_config:to_integer(
        maps:get(<<"timeout_ms">>, MetaCfg, ?DEFAULT_TIMEOUT_MS),
        ?DEFAULT_TIMEOUT_MS
    )),
    #{
        configured => Endpoint =/= <<>>,
        endpoint => Endpoint,
        api_key => ApiKey,
        provider => Provider,
        timeout_ms => TimeoutMs
    }.

pick_env_or_cfg(EnvVar, CfgMap, Keys, Default) ->
    case os:getenv(EnvVar) of
        false ->
            pick_bin(CfgMap, Keys, Default);
        "" ->
            pick_bin(CfgMap, Keys, Default);
        Val ->
            case string:trim(Val) of
                "" -> pick_bin(CfgMap, Keys, Default);
                Trimmed -> list_to_binary(Trimmed)
            end
    end.

resolve_index(Payload, Meta) ->
    case pick_bin(Payload, [<<"index_name">>, <<"indexName">>, <<"index">>, <<"name">>], <<>>) of
        <<>> ->
            case pick_bin(workerd_rpc_config:ensure_map(Meta), [<<"binding_name">>], <<>>) of
                <<>> -> <<"default">>;
                B -> B
            end;
        Idx ->
            Idx
    end.

pick_bin(Map, Keys, Default) ->
    case pick_val(Map, Keys, undefined) of
        undefined -> Default;
        null -> Default;
        <<>> -> Default;
        "" -> Default;
        Val -> string:trim(workerd_rpc_config:to_binary(Val))
    end.

pick_val(_Map, [], Default) ->
    Default;
pick_val(Map, [K | Rest], Default) when is_map(Map) ->
    case maps:find(K, Map) of
        {ok, V} when V =/= undefined, V =/= null -> V;
        _ -> pick_val(Map, Rest, Default)
    end;
pick_val(_, _, Default) ->
    Default.

url_enc(Bin) ->
    list_to_binary(uri_string:quote(binary_to_list(workerd_rpc_config:to_binary(Bin)))).
