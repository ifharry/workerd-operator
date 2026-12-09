-module(workerd_binding_stream).
-behaviour(workerd_native_binding).

%% Cloudflare Stream native binding plugin (`[stream]`, type: `stream`).
%%
%% Real downstream connector for Mux, MediaMTX, Livepeer, or S3+HLS / generic
%% Stream HTTP origins. Never fabricates fake video assets when unconfigured:
%% returns `{error, <<"downstream_not_configured">>, Hint}` (mapped to HTTP 412
%% Precondition Failed by `workerd_native_bindings`).
%%
%% Configuration precedence:
%%   1. Environment variables:
%%        BINDING_STREAM_ENDPOINT     (required; e.g. "https://api.mux.com")
%%        BINDING_STREAM_API_KEY      (optional for open origins; Bearer or Mux key:secret)
%%        BINDING_STREAM_API_SECRET   (optional Mux token secret / HMAC signing secret)
%%        BINDING_STREAM_PROVIDER     (mux | mediamtx | livepeer | s3_hls | generic; default: mux)
%%        BINDING_STREAM_SIGNING_KEY  (optional override for playback JWT signing)
%%        BINDING_STREAM_TIMEOUT_MS   (optional HTTP timeout ms; default: 15000)
%%   2. BINDINGS_CONFIG_JSON / WorkerdCluster bindings.stream config map.

-export([
    info/0,
    init/1,
    handle_rpc/3,
    handle_http/5,
    stats/0
]).

-define(STATS_TAB, workerd_binding_stream_stats).
-define(DEFAULT_PROVIDER, <<"mux">>).
-define(DEFAULT_TIMEOUT_MS, 15000).
-define(DOWNSTREAM_HINT,
    <<"Configure a real downstream video platform via BINDING_STREAM_ENDPOINT "
      "(and BINDING_STREAM_API_KEY / BINDING_STREAM_PROVIDER=mux|mediamtx|livepeer|s3_hls) "
      "or Helm values bindings.stream.endpoint + bindings.stream.apiKeySecretRef.">>).

%%%===================================================================
%%% workerd_native_binding callbacks
%%%===================================================================

info() ->
    Cfg = resolve_downstream_config(#{}),
    Provider = maps:get(provider, Cfg),
    Configured = maps:get(configured, Cfg),
    #{
        key => <<"stream">>,
        name => <<"Stream">>,
        wrangler_types => [<<"stream">>],
        category => <<"Media">>,
        description => <<"Video library management, direct uploads, live inputs, signed playback tokens, and watermarks via downstream video platform">>,
        toml_block => <<"[stream]">>,
        docs_url => <<"https://developers.cloudflare.com/stream/manage-video-library/bindings/">>,
        default_enabled => true,
        backend => <<"downstream:", Provider/binary>>,
        requires_downstream => true,
        downstream_configured => Configured,
        downstream_provider => Provider,
        downstream_hint => ?DOWNSTREAM_HINT,
        methods => [
            <<"upload">>,
            <<"get">>,
            <<"list">>,
            <<"delete">>,
            <<"update">>,
            <<"create_direct_upload">>,
            <<"create_live_input">>,
            <<"live_input_get">>,
            <<"live_input_list">>,
            <<"live_input_delete">>,
            <<"video_get">>,
            <<"video_update">>,
            <<"video_delete">>,
            <<"video_sign">>,
            <<"watermarks_list">>,
            <<"watermarks_create">>,
            <<"watermarks_delete">>
        ]
    }.

init(_Config) ->
    ensure_stats_table(),
    _ = application:ensure_all_started(inets),
    ok.

stats() ->
    Cfg = resolve_downstream_config(#{}),
    ReqTotal = stat_get(requests_total, 0),
    ReqErrors = stat_get(requests_errors, 0),
    #{
        <<"resource_count">> => ReqTotal,
        <<"requests_total">> => ReqTotal,
        <<"requests_errors">> => ReqErrors,
        <<"requires_downstream">> => true,
        <<"downstream_configured">> => maps:get(configured, Cfg),
        <<"downstream_provider">> => maps:get(provider, Cfg),
        <<"downstream_hint">> => ?DOWNSTREAM_HINT
    }.

handle_rpc(Op, Payload, Meta) ->
    ensure_stats_table(),
    Cfg = resolve_downstream_config(Meta),
    case maps:get(configured, Cfg) of
        false ->
            stat_inc(requests_errors),
            {error, <<"downstream_not_configured">>, ?DOWNSTREAM_HINT};
        true ->
            stat_inc(requests_total),
            Res = dispatch_op(normalize_op(Op), workerd_rpc_config:ensure_map(Payload), Cfg),
            case Res of
                {error, _, _} -> stat_inc(requests_errors);
                _ -> ok
            end,
            Res
    end.

handle_http(<<"POST">>, [<<"upload">>], Headers, Body, Meta) ->
    ensure_stats_table(),
    Cfg = resolve_downstream_config(Meta),
    case maps:get(configured, Cfg) of
        false ->
            stat_inc(requests_errors),
            http_json_error(412, <<"downstream_not_configured">>, ?DOWNSTREAM_HINT);
        true ->
            stat_inc(requests_total),
            ContentType = maps:get(<<"content-type">>, Headers, <<"application/octet-stream">>),
            ExtraMeta = decode_header_meta(maps:get(<<"x-stream-meta">>, Headers, <<>>)),
            Payload = ExtraMeta#{
                <<"data_base64">> => base64:encode(Body),
                <<"content_type">> => ContentType,
                <<"size">> => byte_size(Body)
            },
            case dispatch_op(<<"upload">>, Payload, Cfg) of
                {ok, Result} ->
                    Json = workerd_rpc_config:json_encode(#{<<"ok">> => true, <<"result">> => Result}),
                    {reply, 200, [{<<"Content-Type">>, <<"application/json">>}], Json};
                {error, <<"not_found">> = Code, Msg} ->
                    stat_inc(requests_errors),
                    http_json_error(404, Code, Msg);
                {error, <<"downstream_not_configured">> = Code, Msg} ->
                    stat_inc(requests_errors),
                    http_json_error(412, Code, Msg);
                {error, Code, Msg} ->
                    stat_inc(requests_errors),
                    http_json_error(502, Code, Msg)
            end
    end;
handle_http(Method, SubPath, _Headers, _Body, _Meta) ->
    PathBin = iolist_to_binary(lists:join(<<"/">>, SubPath)),
    http_json_error(
        405,
        <<"method_not_allowed">>,
        <<"Unsupported Stream HTTP request ", Method/binary, " /", PathBin/binary,
          "; use POST /rpc/v1/native/stream/:op">>
    ).

%%%===================================================================
%%% Downstream Config Resolution
%%%===================================================================

resolve_downstream_config(Meta) ->
    MetaCfg = workerd_rpc_config:ensure_map(maps:get(<<"config">>, workerd_rpc_config:ensure_map(Meta), #{})),
    BaseCfg = maps:merge(workerd_rpc_config:binding_config(<<"stream">>), MetaCfg),
    Endpoint = trim_trailing_slash(first_non_empty_bin([
        os_env_bin("BINDING_STREAM_ENDPOINT"),
        map_bin(BaseCfg, [<<"endpoint">>, <<"baseUrl">>, <<"base_url">>, <<"url">>]),
        app_env_bin(stream_endpoint)
    ])),
    ApiKey = first_non_empty_bin([
        os_env_bin("BINDING_STREAM_API_KEY"),
        map_bin(BaseCfg, [<<"apiKey">>, <<"api_key">>, <<"token">>]),
        app_env_bin(stream_api_key)
    ]),
    ApiSecret = first_non_empty_bin([
        os_env_bin("BINDING_STREAM_API_SECRET"),
        map_bin(BaseCfg, [<<"apiSecret">>, <<"api_secret">>, <<"secret">>]),
        app_env_bin(stream_api_secret)
    ]),
    SigningKey = first_non_empty_bin([
        os_env_bin("BINDING_STREAM_SIGNING_KEY"),
        map_bin(BaseCfg, [<<"signingKey">>, <<"signing_key">>]),
        ApiSecret,
        ApiKey
    ]),
    RawProvider = first_non_empty_bin([
        os_env_bin("BINDING_STREAM_PROVIDER"),
        map_bin(BaseCfg, [<<"provider">>]),
        app_env_bin(stream_provider),
        ?DEFAULT_PROVIDER
    ]),
    Provider = normalize_provider(RawProvider),
    TimeoutMs = resolve_timeout_ms(BaseCfg),
    #{
        configured => Endpoint =/= <<>>,
        endpoint => Endpoint,
        api_key => ApiKey,
        api_secret => ApiSecret,
        signing_key => SigningKey,
        provider => Provider,
        timeout_ms => TimeoutMs
    }.

normalize_provider(Raw) ->
    case string:lowercase(string:trim(Raw)) of
        <<"mux">> -> <<"mux">>;
        <<"mediamtx">> -> <<"mediamtx">>;
        <<"livepeer">> -> <<"livepeer">>;
        <<"s3_hls">> -> <<"s3_hls">>;
        <<"s3-hls">> -> <<"s3_hls">>;
        <<"s3">> -> <<"s3_hls">>;
        <<"hls">> -> <<"s3_hls">>;
        <<"cloudflare">> -> <<"s3_hls">>;
        <<"generic">> -> <<"s3_hls">>;
        <<"http">> -> <<"s3_hls">>;
        <<>> -> ?DEFAULT_PROVIDER;
        Other -> Other
    end.

resolve_timeout_ms(BaseCfg) ->
    case os_env_bin("BINDING_STREAM_TIMEOUT_MS") of
        <<>> ->
            Raw = maps:get(<<"timeout_ms">>, BaseCfg, maps:get(<<"timeoutMs">>, BaseCfg, ?DEFAULT_TIMEOUT_MS)),
            max(500, workerd_rpc_config:to_integer(Raw, ?DEFAULT_TIMEOUT_MS));
        Val ->
            max(500, workerd_rpc_config:to_integer(Val, ?DEFAULT_TIMEOUT_MS))
    end.

%%%===================================================================
%%% Operation Dispatch
%%%===================================================================

normalize_op(<<"get">>) -> <<"video_get">>;
normalize_op(<<"update">>) -> <<"video_update">>;
normalize_op(<<"delete">>) -> <<"video_delete">>;
normalize_op(<<"sign">>) -> <<"video_sign">>;
normalize_op(<<"create_signed_token">>) -> <<"video_sign">>;
normalize_op(<<"createDirectUpload">>) -> <<"create_direct_upload">>;
normalize_op(<<"createLiveInput">>) -> <<"create_live_input">>;
normalize_op(<<"getLiveInput">>) -> <<"live_input_get">>;
normalize_op(<<"listLiveInputs">>) -> <<"live_input_list">>;
normalize_op(<<"deleteLiveInput">>) -> <<"live_input_delete">>;
normalize_op(Op) -> workerd_rpc_config:to_binary(Op).

dispatch_op(<<"upload">>, Payload, Cfg) ->
    op_upload(Payload, Cfg);
dispatch_op(<<"create_direct_upload">>, Payload, Cfg) ->
    op_create_direct_upload(Payload, Cfg);
dispatch_op(<<"list">>, Payload, Cfg) ->
    op_list(Payload, Cfg);
dispatch_op(<<"video_get">>, Payload, Cfg) ->
    with_uid(Payload, fun(Uid) -> op_video_get(Uid, Cfg) end);
dispatch_op(<<"video_update">>, Payload, Cfg) ->
    with_uid(Payload, fun(Uid) -> op_video_update(Uid, Payload, Cfg) end);
dispatch_op(<<"video_delete">>, Payload, Cfg) ->
    with_uid(Payload, fun(Uid) -> op_video_delete(Uid, Cfg) end);
dispatch_op(<<"video_sign">>, Payload, Cfg) ->
    with_uid(Payload, fun(Uid) -> op_video_sign(Uid, Payload, Cfg) end);
dispatch_op(<<"create_live_input">>, Payload, Cfg) ->
    op_create_live_input(Payload, Cfg);
dispatch_op(<<"live_input_get">>, Payload, Cfg) ->
    with_uid(Payload, fun(Uid) -> op_live_input_get(Uid, Cfg) end);
dispatch_op(<<"live_input_list">>, Payload, Cfg) ->
    op_live_input_list(Payload, Cfg);
dispatch_op(<<"live_input_delete">>, Payload, Cfg) ->
    with_uid(Payload, fun(Uid) -> op_live_input_delete(Uid, Cfg) end);
dispatch_op(<<"watermarks_list">>, Payload, Cfg) ->
    op_watermarks_list(Payload, Cfg);
dispatch_op(<<"watermarks_create">>, Payload, Cfg) ->
    op_watermarks_create(Payload, Cfg);
dispatch_op(<<"watermarks_delete">>, Payload, Cfg) ->
    with_uid(Payload, fun(Uid) -> op_watermarks_delete(Uid, Cfg) end);
dispatch_op(Op, _Payload, _Cfg) ->
    {error, <<"unsupported_op">>, <<"Stream binding does not support op '", Op/binary, "'">>}.

with_uid(Payload, Fun) ->
    Uid = first_non_empty_bin([
        map_bin(Payload, [<<"uid">>, <<"id">>, <<"videoId">>, <<"video_id">>])
    ]),
    case Uid of
        <<>> -> {error, <<"invalid_argument">>, <<"Missing required parameter 'uid'">>};
        _ -> Fun(Uid)
    end.

%%%===================================================================
%%% Video Upload / Direct Upload / Library Operations
%%%===================================================================

op_upload(Payload, #{provider := <<"mux">>} = Cfg) ->
    Url = map_bin(Payload, [<<"url">>, <<"sourceUrl">>]),
    DataB64 = map_bin(Payload, [<<"data_base64">>, <<"data">>]),
    Policy = playback_policy(Payload),
    MetaObj = workerd_rpc_config:ensure_map(maps:get(<<"meta">>, Payload, #{})),
    ReqBody0 = #{
        <<"playback_policy">> => [Policy]
    },
    ReqBody1 = case Url of
        <<>> -> ReqBody0;
        _ -> ReqBody0#{<<"input">> => [#{<<"url">> => Url}]}
    end,
    ReqBody2 = case DataB64 of
        <<>> -> ReqBody1;
        _ -> ReqBody1#{
            <<"data_base64">> => DataB64,
            <<"content_type">> => map_bin(Payload, [<<"content_type">>, <<"contentType">>], <<"video/mp4">>)
        }
    end,
    ReqBody = case map_size(MetaObj) of
        0 -> ReqBody2;
        _ -> ReqBody2#{<<"passthrough">> => workerd_rpc_config:json_encode(MetaObj), <<"meta">> => MetaObj}
    end,
    case downstream_request(post, <<"/video/v1/assets">>, ReqBody, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_video(Resp, <<"mux">>)};
        {error, _, _} = Err -> Err
    end;

op_upload(Payload, #{provider := <<"livepeer">>} = Cfg) ->
    Url = map_bin(Payload, [<<"url">>, <<"sourceUrl">>]),
    Name = first_non_empty_bin([
        map_bin(Payload, [<<"name">>]),
        map_bin(workerd_rpc_config:ensure_map(maps:get(<<"meta">>, Payload, #{})), [<<"name">>]),
        <<"stream-upload">>
    ]),
    {Path, ReqBody} = case Url of
        <<>> ->
            {<<"/asset/request-upload">>, #{
                <<"name">> => Name,
                <<"data_base64">> => map_bin(Payload, [<<"data_base64">>, <<"data">>]),
                <<"content_type">> => map_bin(Payload, [<<"content_type">>, <<"contentType">>], <<"video/mp4">>)
            }};
        _ ->
            {<<"/asset/import">>, #{<<"name">> => Name, <<"url">> => Url}}
    end,
    case downstream_request(post, Path, ReqBody, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_video(Resp, <<"livepeer">>)};
        {error, _, _} = Err -> Err
    end;

op_upload(Payload, #{provider := <<"mediamtx">>} = Cfg) ->
    Name = first_non_empty_bin([
        map_bin(Payload, [<<"name">>, <<"uid">>]),
        map_bin(workerd_rpc_config:ensure_map(maps:get(<<"meta">>, Payload, #{})), [<<"name">>]),
        generate_id(<<"vid">>)
    ]),
    Path = <<"/v3/config/paths/add/", (uri_quote(Name))/binary>>,
    ReqBody = #{
        <<"name">> => Name,
        <<"source">> => map_bin(Payload, [<<"url">>, <<"source">>], <<"publisher">>),
        <<"meta">> => workerd_rpc_config:ensure_map(maps:get(<<"meta">>, Payload, #{}))
    },
    case downstream_request(post, Path, ReqBody, Cfg) of
        {ok, _Status, Resp} ->
            Base = normalize_video(Resp, <<"mediamtx">>),
            {ok, Base#{<<"uid">> => first_non_empty_bin([maps:get(<<"uid">>, Base, <<>>), Name])}};
        {error, _, _} = Err -> Err
    end;

op_upload(Payload, #{provider := Provider} = Cfg) ->
    Url = map_bin(Payload, [<<"url">>, <<"sourceUrl">>]),
    Path = case Url of
        <<>> -> <<"/stream">>;
        _ -> <<"/stream/copy">>
    end,
    case downstream_request(post, Path, Payload, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_video(Resp, Provider)};
        {error, _, _} = Err -> Err
    end.

op_create_direct_upload(Payload, #{provider := <<"mux">>} = Cfg) ->
    CorsOrigin = first_non_empty_bin([
        map_bin(Payload, [<<"corsOrigin">>, <<"cors_origin">>]),
        <<"*">>
    ]),
    MaxDur = workerd_rpc_config:to_integer(
        maps:get(<<"maxDurationSeconds">>, Payload, maps:get(<<"max_duration_seconds">>, Payload, 3600)),
        3600
    ),
    ReqBody = #{
        <<"cors_origin">> => CorsOrigin,
        <<"timeout">> => MaxDur,
        <<"new_asset_settings">> => #{
            <<"playback_policy">> => [playback_policy(Payload)]
        }
    },
    case downstream_request(post, <<"/video/v1/uploads">>, ReqBody, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_direct_upload(Resp, <<"mux">>)};
        {error, _, _} = Err -> Err
    end;

op_create_direct_upload(Payload, #{provider := <<"livepeer">>} = Cfg) ->
    Name = first_non_empty_bin([
        map_bin(Payload, [<<"name">>]),
        <<"direct-upload">>
    ]),
    case downstream_request(post, <<"/asset/request-upload">>, Payload#{<<"name">> => Name}, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_direct_upload(Resp, <<"livepeer">>)};
        {error, _, _} = Err -> Err
    end;

op_create_direct_upload(Payload, #{provider := <<"mediamtx">>} = Cfg) ->
    Name = first_non_empty_bin([map_bin(Payload, [<<"name">>, <<"uid">>]), generate_id(<<"up">>)]),
    Path = <<"/v3/config/paths/add/", (uri_quote(Name))/binary>>,
    case downstream_request(post, Path, #{<<"name">> => Name, <<"source">> => <<"publisher">>}, Cfg) of
        {ok, _Status, Resp} ->
            Norm = normalize_direct_upload(Resp, <<"mediamtx">>),
            {ok, Norm#{<<"uid">> => first_non_empty_bin([maps:get(<<"uid">>, Norm, <<>>), Name])}};
        {error, _, _} = Err -> Err
    end;

op_create_direct_upload(Payload, #{provider := Provider} = Cfg) ->
    case downstream_request(post, <<"/stream/direct_upload">>, Payload, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_direct_upload(Resp, Provider)};
        {error, _, _} = Err -> Err
    end.

op_list(Payload, #{provider := <<"mux">>} = Cfg) ->
    QS = build_query_string(Payload, [<<"limit">>, <<"page">>]),
    case downstream_request(get, <<"/video/v1/assets", QS/binary>>, undefined, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_video_list(Resp, <<"mux">>)};
        {error, _, _} = Err -> Err
    end;

op_list(_Payload, #{provider := <<"livepeer">>} = Cfg) ->
    case downstream_request(get, <<"/asset">>, undefined, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_video_list(Resp, <<"livepeer">>)};
        {error, _, _} = Err -> Err
    end;

op_list(_Payload, #{provider := <<"mediamtx">>} = Cfg) ->
    case downstream_request(get, <<"/v3/paths/list">>, undefined, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_video_list(Resp, <<"mediamtx">>)};
        {error, _, _} = Err -> Err
    end;

op_list(Payload, #{provider := Provider} = Cfg) ->
    QS = build_query_string(Payload, [<<"limit">>, <<"search">>, <<"status">>, <<"after">>, <<"before">>]),
    case downstream_request(get, <<"/stream", QS/binary>>, undefined, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_video_list(Resp, Provider)};
        {error, _, _} = Err -> Err
    end.

op_video_get(Uid, #{provider := <<"mux">>} = Cfg) ->
    case downstream_request(get, <<"/video/v1/assets/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_video(Resp, <<"mux">>)};
        {error, _, _} = Err -> Err
    end;

op_video_get(Uid, #{provider := <<"livepeer">>} = Cfg) ->
    case downstream_request(get, <<"/asset/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_video(Resp, <<"livepeer">>)};
        {error, _, _} = Err -> Err
    end;

op_video_get(Uid, #{provider := <<"mediamtx">>} = Cfg) ->
    case downstream_request(get, <<"/v3/paths/get/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_video(Resp, <<"mediamtx">>)};
        {error, _, _} = Err -> Err
    end;

op_video_get(Uid, #{provider := Provider} = Cfg) ->
    case downstream_request(get, <<"/stream/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_video(Resp, Provider)};
        {error, _, _} = Err -> Err
    end.

op_video_update(Uid, Payload, #{provider := <<"mux">>} = Cfg) ->
    MetaObj = maps:remove(<<"uid">>, Payload),
    case downstream_request(patch, <<"/video/v1/assets/", (uri_quote(Uid))/binary>>, MetaObj, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_video(Resp, <<"mux">>)};
        {error, _, _} = Err -> Err
    end;

op_video_update(Uid, Payload, #{provider := <<"livepeer">>} = Cfg) ->
    MetaObj = maps:remove(<<"uid">>, Payload),
    case downstream_request(patch, <<"/asset/", (uri_quote(Uid))/binary>>, MetaObj, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_video(Resp, <<"livepeer">>)};
        {error, _, _} = Err -> Err
    end;

op_video_update(Uid, Payload, #{provider := <<"mediamtx">>} = Cfg) ->
    MetaObj = maps:remove(<<"uid">>, Payload),
    case downstream_request(patch, <<"/v3/config/paths/patch/", (uri_quote(Uid))/binary>>, MetaObj, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_video(Resp, <<"mediamtx">>)};
        {error, _, _} = Err -> Err
    end;

op_video_update(Uid, Payload, #{provider := Provider} = Cfg) ->
    MetaObj = maps:remove(<<"uid">>, Payload),
    case downstream_request(post, <<"/stream/", (uri_quote(Uid))/binary>>, MetaObj, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_video(Resp, Provider)};
        {error, _, _} = Err -> Err
    end.

op_video_delete(Uid, #{provider := <<"mux">>} = Cfg) ->
    case downstream_request(delete, <<"/video/v1/assets/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, _Resp} -> {ok, #{<<"uid">> => Uid, <<"deleted">> => true, <<"provider">> => <<"mux">>}};
        {error, _, _} = Err -> Err
    end;

op_video_delete(Uid, #{provider := <<"livepeer">>} = Cfg) ->
    case downstream_request(delete, <<"/asset/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, _Resp} -> {ok, #{<<"uid">> => Uid, <<"deleted">> => true, <<"provider">> => <<"livepeer">>}};
        {error, _, _} = Err -> Err
    end;

op_video_delete(Uid, #{provider := <<"mediamtx">>} = Cfg) ->
    case downstream_request(delete, <<"/v3/config/paths/delete/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, _Resp} -> {ok, #{<<"uid">> => Uid, <<"deleted">> => true, <<"provider">> => <<"mediamtx">>}};
        {error, _, _} = Err -> Err
    end;

op_video_delete(Uid, #{provider := Provider} = Cfg) ->
    case downstream_request(delete, <<"/stream/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, _Resp} -> {ok, #{<<"uid">> => Uid, <<"deleted">> => true, <<"provider">> => Provider}};
        {error, _, _} = Err -> Err
    end.

op_video_sign(Uid, Payload, #{provider := <<"mux">>, signing_key := SigningKey} = Cfg) ->
    ReqBody = #{<<"policy">> => <<"signed">>},
    case downstream_request(post, <<"/video/v1/assets/", (uri_quote(Uid))/binary, "/playback-ids">>, ReqBody, Cfg) of
        {ok, _Status, Resp} ->
            Data = unwrap_data(Resp),
            case map_bin(Data, [<<"token">>]) of
                <<>> ->
                    PlaybackId = first_non_empty_bin([map_bin(Data, [<<"id">>, <<"playback_id">>]), Uid]),
                    Exp = resolve_exp(Payload),
                    Tok = sign_jwt(PlaybackId, Exp, Payload, SigningKey),
                    {ok, #{
                        <<"uid">> => Uid,
                        <<"playbackId">> => PlaybackId,
                        <<"token">> => Tok,
                        <<"exp">> => Exp,
                        <<"provider">> => <<"mux">>
                    }};
                Token ->
                    {ok, #{
                        <<"uid">> => Uid,
                        <<"token">> => Token,
                        <<"provider">> => <<"mux">>
                    }}
            end;
        {error, _, _} = Err -> Err
    end;

op_video_sign(Uid, Payload, #{provider := <<"livepeer">>, signing_key := SigningKey} = Cfg) ->
    case downstream_request(get, <<"/asset/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, Resp} ->
            Data = unwrap_data(Resp),
            PlaybackId = first_non_empty_bin([map_bin(Data, [<<"playbackId">>, <<"id">>]), Uid]),
            Exp = resolve_exp(Payload),
            Tok = sign_jwt(PlaybackId, Exp, Payload, SigningKey),
            {ok, #{
                <<"uid">> => Uid,
                <<"playbackId">> => PlaybackId,
                <<"token">> => Tok,
                <<"exp">> => Exp,
                <<"provider">> => <<"livepeer">>
            }};
        {error, _, _} = Err -> Err
    end;

op_video_sign(Uid, Payload, #{provider := <<"mediamtx">>, signing_key := SigningKey} = Cfg) ->
    case downstream_request(get, <<"/v3/paths/get/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, _Resp} ->
            Exp = resolve_exp(Payload),
            Tok = sign_jwt(Uid, Exp, Payload, SigningKey),
            {ok, #{
                <<"uid">> => Uid,
                <<"token">> => Tok,
                <<"exp">> => Exp,
                <<"provider">> => <<"mediamtx">>
            }};
        {error, _, _} = Err -> Err
    end;

op_video_sign(Uid, Payload, #{provider := Provider, signing_key := SigningKey} = Cfg) ->
    ReqBody = maps:remove(<<"uid">>, Payload),
    case downstream_request(post, <<"/stream/", (uri_quote(Uid))/binary, "/token">>, ReqBody, Cfg) of
        {ok, _Status, Resp} ->
            Data = unwrap_data(Resp),
            Token = case map_bin(Data, [<<"token">>]) of
                <<>> -> sign_jwt(Uid, resolve_exp(Payload), Payload, SigningKey);
                T -> T
            end,
            {ok, #{
                <<"uid">> => Uid,
                <<"token">> => Token,
                <<"provider">> => Provider
            }};
        {error, _, _} = Err -> Err
    end.

%%%===================================================================
%%% Live Input Operations
%%%===================================================================

op_create_live_input(Payload, #{provider := <<"mux">>} = Cfg) ->
    Policy = playback_policy(Payload),
    ReqBody0 = #{
        <<"playback_policy">> => [Policy],
        <<"new_asset_settings">> => #{<<"playback_policy">> => [Policy]}
    },
    ReqBody1 = case maps:find(<<"latencyMode">>, Payload) of
        {ok, LM} -> ReqBody0#{<<"latency_mode">> => LM};
        error -> ReqBody0
    end,
    ReqBody2 = case maps:find(<<"reconnectWindow">>, Payload) of
        {ok, RW} -> ReqBody1#{<<"reconnect_window">> => RW};
        error -> ReqBody1
    end,
    MetaObj = workerd_rpc_config:ensure_map(maps:get(<<"meta">>, Payload, #{})),
    ReqBody = case map_size(MetaObj) of
        0 -> ReqBody2;
        _ -> ReqBody2#{<<"passthrough">> => workerd_rpc_config:json_encode(MetaObj), <<"meta">> => MetaObj}
    end,
    case downstream_request(post, <<"/video/v1/live-streams">>, ReqBody, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_live_input(Resp, <<"mux">>)};
        {error, _, _} = Err -> Err
    end;

op_create_live_input(Payload, #{provider := <<"livepeer">>} = Cfg) ->
    Name = first_non_empty_bin([
        map_bin(Payload, [<<"name">>]),
        map_bin(workerd_rpc_config:ensure_map(maps:get(<<"meta">>, Payload, #{})), [<<"name">>]),
        <<"live-input">>
    ]),
    case downstream_request(post, <<"/stream">>, Payload#{<<"name">> => Name}, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_live_input(Resp, <<"livepeer">>)};
        {error, _, _} = Err -> Err
    end;

op_create_live_input(Payload, #{provider := <<"mediamtx">>} = Cfg) ->
    Name = first_non_empty_bin([
        map_bin(Payload, [<<"name">>, <<"uid">>]),
        map_bin(workerd_rpc_config:ensure_map(maps:get(<<"meta">>, Payload, #{})), [<<"name">>]),
        generate_id(<<"live">>)
    ]),
    Path = <<"/v3/config/paths/add/", (uri_quote(Name))/binary>>,
    case downstream_request(post, Path, #{<<"name">> => Name, <<"source">> => <<"publisher">>}, Cfg) of
        {ok, _Status, Resp} ->
            Norm = normalize_live_input(Resp, <<"mediamtx">>),
            {ok, Norm#{<<"uid">> => first_non_empty_bin([maps:get(<<"uid">>, Norm, <<>>), Name])}};
        {error, _, _} = Err -> Err
    end;

op_create_live_input(Payload, #{provider := Provider} = Cfg) ->
    case downstream_request(post, <<"/stream/live_inputs">>, Payload, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_live_input(Resp, Provider)};
        {error, _, _} = Err -> Err
    end.

op_live_input_get(Uid, #{provider := <<"mux">>} = Cfg) ->
    case downstream_request(get, <<"/video/v1/live-streams/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_live_input(Resp, <<"mux">>)};
        {error, _, _} = Err -> Err
    end;

op_live_input_get(Uid, #{provider := <<"livepeer">>} = Cfg) ->
    case downstream_request(get, <<"/stream/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_live_input(Resp, <<"livepeer">>)};
        {error, _, _} = Err -> Err
    end;

op_live_input_get(Uid, #{provider := <<"mediamtx">>} = Cfg) ->
    case downstream_request(get, <<"/v3/paths/get/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_live_input(Resp, <<"mediamtx">>)};
        {error, _, _} = Err -> Err
    end;

op_live_input_get(Uid, #{provider := Provider} = Cfg) ->
    case downstream_request(get, <<"/stream/live_inputs/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_live_input(Resp, Provider)};
        {error, _, _} = Err -> Err
    end.

op_live_input_list(Payload, #{provider := <<"mux">>} = Cfg) ->
    QS = build_query_string(Payload, [<<"limit">>, <<"page">>]),
    case downstream_request(get, <<"/video/v1/live-streams", QS/binary>>, undefined, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_live_input_list(Resp, <<"mux">>)};
        {error, _, _} = Err -> Err
    end;

op_live_input_list(_Payload, #{provider := <<"livepeer">>} = Cfg) ->
    case downstream_request(get, <<"/stream">>, undefined, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_live_input_list(Resp, <<"livepeer">>)};
        {error, _, _} = Err -> Err
    end;

op_live_input_list(_Payload, #{provider := <<"mediamtx">>} = Cfg) ->
    case downstream_request(get, <<"/v3/paths/list">>, undefined, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_live_input_list(Resp, <<"mediamtx">>)};
        {error, _, _} = Err -> Err
    end;

op_live_input_list(_Payload, #{provider := Provider} = Cfg) ->
    case downstream_request(get, <<"/stream/live_inputs">>, undefined, Cfg) of
        {ok, _Status, Resp} -> {ok, normalize_live_input_list(Resp, Provider)};
        {error, _, _} = Err -> Err
    end.

op_live_input_delete(Uid, #{provider := <<"mux">>} = Cfg) ->
    case downstream_request(delete, <<"/video/v1/live-streams/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, _Resp} -> {ok, #{<<"uid">> => Uid, <<"deleted">> => true, <<"provider">> => <<"mux">>}};
        {error, _, _} = Err -> Err
    end;

op_live_input_delete(Uid, #{provider := <<"livepeer">>} = Cfg) ->
    case downstream_request(delete, <<"/stream/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, _Resp} -> {ok, #{<<"uid">> => Uid, <<"deleted">> => true, <<"provider">> => <<"livepeer">>}};
        {error, _, _} = Err -> Err
    end;

op_live_input_delete(Uid, #{provider := <<"mediamtx">>} = Cfg) ->
    case downstream_request(delete, <<"/v3/config/paths/delete/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, _Resp} -> {ok, #{<<"uid">> => Uid, <<"deleted">> => true, <<"provider">> => <<"mediamtx">>}};
        {error, _, _} = Err -> Err
    end;

op_live_input_delete(Uid, #{provider := Provider} = Cfg) ->
    case downstream_request(delete, <<"/stream/live_inputs/", (uri_quote(Uid))/binary>>, undefined, Cfg) of
        {ok, _Status, _Resp} -> {ok, #{<<"uid">> => Uid, <<"deleted">> => true, <<"provider">> => Provider}};
        {error, _, _} = Err -> Err
    end.

%%%===================================================================
%%% Watermark Operations
%%%===================================================================

op_watermarks_list(_Payload, #{provider := Provider} = Cfg) ->
    Path = watermarks_base_path(Provider),
    case downstream_request(get, Path, undefined, Cfg) of
        {ok, _Status, Resp} ->
            Items = extract_list(Resp),
            {ok, #{<<"watermarks">> => Items, <<"total">> => length(Items), <<"provider">> => Provider}};
        {error, _, _} = Err -> Err
    end.

op_watermarks_create(Payload, #{provider := Provider} = Cfg) ->
    Path = watermarks_base_path(Provider),
    case downstream_request(post, Path, Payload, Cfg) of
        {ok, _Status, Resp} ->
            Data = unwrap_data(Resp),
            {ok, Data#{<<"provider">> => Provider}};
        {error, _, _} = Err -> Err
    end.

op_watermarks_delete(Uid, #{provider := Provider} = Cfg) ->
    Path = <<(watermarks_base_path(Provider))/binary, "/", (uri_quote(Uid))/binary>>,
    case downstream_request(delete, Path, undefined, Cfg) of
        {ok, _Status, _Resp} ->
            {ok, #{<<"uid">> => Uid, <<"deleted">> => true, <<"provider">> => Provider}};
        {error, _, _} = Err -> Err
    end.

watermarks_base_path(<<"mux">>) -> <<"/video/v1/watermarks">>;
watermarks_base_path(<<"mediamtx">>) -> <<"/v3/watermarks">>;
watermarks_base_path(<<"livepeer">>) -> <<"/watermarks">>;
watermarks_base_path(_) -> <<"/stream/watermarks">>.

%%%===================================================================
%%% Downstream HTTP Client (Real OTP httpc)
%%%===================================================================

downstream_request(Method, Path, BodyTerm, #{endpoint := Endpoint, timeout_ms := TimeoutMs} = Cfg) ->
    FullUrl = join_url(Endpoint, Path),
    ensure_httpc_started(FullUrl),
    Headers = build_auth_headers(Cfg),
    Req = case Method of
        M when M =:= get; M =:= delete; M =:= head ->
            {binary_to_list(FullUrl), Headers};
        _ ->
            BodyBin = case BodyTerm of
                undefined -> <<"{}">>;
                B when is_binary(B) -> B;
                Term -> workerd_rpc_config:json_encode(Term)
            end,
            {binary_to_list(FullUrl), Headers, "application/json", BodyBin}
    end,
    HttpOpts = [{timeout, TimeoutMs}, {connect_timeout, min(TimeoutMs, 5000)}],
    case httpc:request(Method, Req, HttpOpts, [{body_format, binary}]) of
        {ok, {{_Vsn, Status, _Reason}, _RespHeaders, RespBody}} when Status >= 200, Status < 300 ->
            Decoded = decode_response_body(RespBody),
            {ok, Status, Decoded};
        {ok, {{_Vsn, 404, _Reason}, _RespHeaders, RespBody}} ->
            Msg = extract_error_message(404, RespBody),
            {error, <<"not_found">>, Msg};
        {ok, {{_Vsn, Status, _Reason}, _RespHeaders, RespBody}} when Status =:= 401; Status =:= 403 ->
            Msg = extract_error_message(Status, RespBody),
            {error, <<"downstream_unauthorized">>, Msg};
        {ok, {{_Vsn, Status, _Reason}, _RespHeaders, RespBody}} ->
            Msg = extract_error_message(Status, RespBody),
            {error, <<"downstream_http_error">>, Msg};
        {error, Reason} ->
            Msg = iolist_to_binary(io_lib:format(
                "Stream downstream request to ~s failed: ~p", [FullUrl, Reason]
            )),
            {error, <<"downstream_unreachable">>, Msg}
    end.

ensure_httpc_started(Url) ->
    _ = application:ensure_all_started(inets),
    case Url of
        <<"https://", _/binary>> ->
            _ = application:ensure_all_started(ssl),
            ok;
        _ ->
            ok
    end.

build_auth_headers(#{provider := Provider, api_key := ApiKey, api_secret := ApiSecret}) ->
    Base = [{"accept", "application/json"}],
    case {Provider, ApiKey, ApiSecret} of
        {_, <<>>, _} ->
            Base;
        {<<"mux">>, Key, Secret} ->
            AuthVal = case binary:match(Key, <<":">>) of
                nomatch when Secret =/= <<>> ->
                    Encoded = base64:encode(<<Key/binary, ":", Secret/binary>>),
                    "Basic " ++ binary_to_list(Encoded);
                nomatch ->
                    "Bearer " ++ binary_to_list(Key);
                _ ->
                    Encoded = base64:encode(Key),
                    "Basic " ++ binary_to_list(Encoded)
            end,
            [{"authorization", AuthVal} | Base];
        {_, Key, _} ->
            AuthVal = case binary:match(Key, <<":">>) of
                nomatch -> "Bearer " ++ binary_to_list(Key);
                _ -> "Basic " ++ binary_to_list(base64:encode(Key))
            end,
            [{"authorization", AuthVal}, {"x-api-key", binary_to_list(Key)} | Base]
    end.

decode_response_body(<<>>) ->
    #{};
decode_response_body(Bin) ->
    case workerd_rpc_config:json_decode(Bin) of
        {ok, Term} -> Term;
        {error, _} -> #{<<"raw">> => Bin}
    end.

extract_error_message(Status, RespBody) ->
    Detail = case decode_response_body(RespBody) of
        #{<<"error">> := #{<<"message">> := M}} -> workerd_rpc_config:to_binary(M);
        #{<<"error">> := #{<<"messages">> := [M | _]}} -> workerd_rpc_config:to_binary(M);
        #{<<"errors">> := [#{<<"message">> := M} | _]} -> workerd_rpc_config:to_binary(M);
        #{<<"errors">> := [M | _]} -> workerd_rpc_config:to_binary(M);
        #{<<"message">> := M} -> workerd_rpc_config:to_binary(M);
        _ when RespBody =/= <<>> -> RespBody;
        _ -> <<"Downstream error">>
    end,
    iolist_to_binary(io_lib:format("Stream downstream HTTP ~p: ~s", [Status, Detail])).

%%%===================================================================
%%% Response Normalization (Cloudflare Stream Contract)
%%%===================================================================

normalize_video(Resp, Provider) ->
    Data = unwrap_data(Resp),
    Uid = first_non_empty_bin([
        map_bin(Data, [<<"uid">>, <<"id">>, <<"name">>])
    ]),
    PlaybackIds = maps:get(<<"playback_ids">>, Data, []),
    Playback = build_playback_urls(Data, PlaybackIds, Provider),
    StatusObj = normalize_status(maps:get(<<"status">>, Data, <<"ready">>)),
    Ready = case maps:find(<<"readyToStream">>, Data) of
        {ok, B} when is_boolean(B) -> B;
        _ -> maps:get(<<"state">>, StatusObj, <<>>) =:= <<"ready">>
    end,
    MetaObj = extract_meta(Data),
    #{
        <<"uid">> => Uid,
        <<"status">> => StatusObj,
        <<"readyToStream">> => Ready,
        <<"duration">> => maps:get(<<"duration">>, Data, null),
        <<"created">> => first_non_empty_bin([
            map_bin(Data, [<<"created">>, <<"created_at">>, <<"createdAt">>]),
            workerd_rpc_config:iso8601_now()
        ]),
        <<"playback">> => Playback,
        <<"meta">> => MetaObj,
        <<"provider">> => Provider,
        <<"raw">> => Data
    }.

normalize_video_list(Resp, Provider) ->
    Items = extract_list(Resp),
    Videos = [normalize_video(Item, Provider) || Item <- Items],
    #{
        <<"videos">> => Videos,
        <<"total">> => length(Videos),
        <<"provider">> => Provider
    }.

normalize_direct_upload(Resp, Provider) ->
    Data = unwrap_data(Resp),
    Uid = first_non_empty_bin([
        map_bin(Data, [<<"uid">>, <<"id">>, <<"asset_id">>]),
        map_bin(workerd_rpc_config:ensure_map(maps:get(<<"asset">>, Data, #{})), [<<"id">>])
    ]),
    UploadUrl = first_non_empty_bin([
        map_bin(Data, [<<"uploadURL">>, <<"upload_url">>, <<"url">>, <<"tusEndpoint">>])
    ]),
    #{
        <<"uid">> => Uid,
        <<"uploadURL">> => UploadUrl,
        <<"provider">> => Provider,
        <<"raw">> => Data
    }.

normalize_live_input(Resp, Provider) ->
    Data = unwrap_data(Resp),
    Uid = first_non_empty_bin([
        map_bin(Data, [<<"uid">>, <<"id">>, <<"name">>])
    ]),
    StreamKey = map_bin(Data, [<<"stream_key">>, <<"streamKey">>]),
    Rtmps = case maps:get(<<"rtmps">>, Data, undefined) of
        M when is_map(M) -> M;
        _ ->
            DefaultRtmpsUrl = case Provider of
                <<"mux">> -> <<"rtmps://global-live.mux.com:443/app">>;
                <<"livepeer">> -> <<"rtmps://rtmp.livepeer.com/live">>;
                _ -> <<>>
            end,
            #{<<"url">> => DefaultRtmpsUrl, <<"streamKey">> => StreamKey}
    end,
    PlaybackIds = maps:get(<<"playback_ids">>, Data, []),
    #{
        <<"uid">> => Uid,
        <<"status">> => maps:get(<<"status">>, Data, <<"idle">>),
        <<"rtmps">> => Rtmps,
        <<"playback">> => build_playback_urls(Data, PlaybackIds, Provider),
        <<"meta">> => extract_meta(Data),
        <<"provider">> => Provider,
        <<"raw">> => Data
    }.

normalize_live_input_list(Resp, Provider) ->
    Items = extract_list(Resp),
    LiveInputs = [normalize_live_input(Item, Provider) || Item <- Items],
    #{
        <<"liveInputs">> => LiveInputs,
        <<"total">> => length(LiveInputs),
        <<"provider">> => Provider
    }.

build_playback_urls(Data, PlaybackIds, Provider) ->
    case maps:get(<<"playback">>, Data, undefined) of
        M when is_map(M), map_size(M) > 0 ->
            M;
        _ ->
            HlsUrl = case map_bin(Data, [<<"playbackUrl">>, <<"playback_url">>, <<"hls">>]) of
                <<>> ->
                    case {Provider, PlaybackIds} of
                        {<<"mux">>, [#{<<"id">> := Pid} | _]} ->
                            <<"https://stream.mux.com/", (workerd_rpc_config:to_binary(Pid))/binary, ".m3u8">>;
                        {<<"livepeer">>, _} ->
                            case map_bin(Data, [<<"playbackId">>]) of
                                <<>> -> <<>>;
                                LPid -> <<"https://livepeercdn.studio/hls/", LPid/binary, "/index.m3u8">>
                            end;
                        _ ->
                            <<>>
                    end;
                Existing ->
                    Existing
            end,
            DashUrl = map_bin(Data, [<<"dash">>]),
            #{<<"hls">> => HlsUrl, <<"dash">> => DashUrl}
    end.

normalize_status(S) when is_map(S) -> S;
normalize_status(S) -> #{<<"state">> => workerd_rpc_config:to_binary(S)}.

extract_meta(Data) ->
    case maps:get(<<"meta">>, Data, undefined) of
        M when is_map(M) -> M;
        _ ->
            case maps:get(<<"passthrough">>, Data, undefined) of
                Bin when is_binary(Bin), Bin =/= <<>> ->
                    case workerd_rpc_config:json_decode(Bin) of
                        {ok, M} when is_map(M) -> M;
                        _ -> #{<<"passthrough">> => Bin}
                    end;
                _ ->
                    #{}
            end
    end.

unwrap_data(#{<<"result">> := R}) when is_map(R) -> R;
unwrap_data(#{<<"data">> := D}) when is_map(D) -> D;
unwrap_data(M) when is_map(M) -> M;
unwrap_data(_) -> #{}.

extract_list(L) when is_list(L) -> L;
extract_list(#{<<"result">> := L}) when is_list(L) -> L;
extract_list(#{<<"data">> := L}) when is_list(L) -> L;
extract_list(#{<<"items">> := L}) when is_list(L) -> L;
extract_list(#{<<"videos">> := L}) when is_list(L) -> L;
extract_list(#{<<"liveInputs">> := L}) when is_list(L) -> L;
extract_list(#{<<"watermarks">> := L}) when is_list(L) -> L;
extract_list(_) -> [].

%%%===================================================================
%%% JWT Playback Token Signing & Helpers
%%%===================================================================

resolve_exp(Payload) ->
    NowSec = erlang:system_time(second),
    case maps:find(<<"exp">>, Payload) of
        {ok, E} when is_integer(E), E > 0 -> E;
        _ ->
            Ttl = workerd_rpc_config:to_integer(
                maps:get(<<"expiresIn">>, Payload, maps:get(<<"ttl">>, Payload, 3600)),
                3600
            ),
            NowSec + max(60, Ttl)
    end.

sign_jwt(Sub, Exp, Payload, Key) ->
    Secret = case Key of
        <<>> -> <<"workerd-stream-signing-key">>;
        _ -> Key
    end,
    Header = base64url(workerd_rpc_config:json_encode(#{
        <<"alg">> => <<"HS256">>,
        <<"typ">> => <<"JWT">>
    })),
    Claims0 = #{
        <<"sub">> => Sub,
        <<"exp">> => Exp,
        <<"iat">> => erlang:system_time(second)
    },
    Claims = case maps:find(<<"downloadable">>, Payload) of
        {ok, DL} -> Claims0#{<<"downloadable">> => DL =:= true};
        error -> Claims0
    end,
    Body = base64url(workerd_rpc_config:json_encode(Claims)),
    SigningInput = <<Header/binary, ".", Body/binary>>,
    Sig = base64url(crypto:mac(hmac, sha256, Secret, SigningInput)),
    <<SigningInput/binary, ".", Sig/binary>>.

base64url(Bin) ->
    base64:encode(Bin, #{mode => urlsafe, padding => false}).

playback_policy(Payload) ->
    case maps:get(<<"requireSignedURLs">>, Payload, maps:get(<<"require_signed_urls">>, Payload, false)) of
        true -> <<"signed">>;
        _ -> <<"public">>
    end.

build_query_string(Payload, AllowedKeys) ->
    Pairs = lists:filtermap(
        fun(K) ->
            case maps:find(K, Payload) of
                {ok, V} when V =/= undefined, V =/= null, V =/= <<>> ->
                    {true, {binary_to_list(K), binary_to_list(workerd_rpc_config:to_binary(V))}};
                _ ->
                    false
            end
        end,
        AllowedKeys
    ),
    case Pairs of
        [] -> <<>>;
        _ -> <<"?", (list_to_binary(uri_string:compose_query(Pairs)))/binary>>
    end.

decode_header_meta(<<>>) ->
    #{};
decode_header_meta(Bin) ->
    case workerd_rpc_config:json_decode(Bin) of
        {ok, M} when is_map(M) -> M;
        _ -> #{}
    end.

http_json_error(Status, Code, Msg) ->
    Body = workerd_rpc_config:json_encode(#{
        <<"ok">> => false,
        <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}
    }),
    {reply, Status, [{<<"Content-Type">>, <<"application/json">>}], Body}.

join_url(Base, Path) ->
    BaseTrim = trim_trailing_slash(Base),
    case Path of
        <<"/", _/binary>> -> <<BaseTrim/binary, Path/binary>>;
        <<"?", _/binary>> -> <<BaseTrim/binary, Path/binary>>;
        _ -> <<BaseTrim/binary, "/", Path/binary>>
    end.

trim_trailing_slash(Bin) ->
    string:trim(string:trim(Bin), trailing, "/").

uri_quote(Bin) ->
    list_to_binary(uri_string:quote(binary_to_list(workerd_rpc_config:to_binary(Bin)))).

generate_id(Prefix) ->
    Hex = binary:encode_hex(crypto:strong_rand_bytes(8), lowercase),
    <<Prefix/binary, "-", Hex/binary>>.

os_env_bin(Key) ->
    case os:getenv(Key) of
        false -> <<>>;
        Val -> list_to_binary(string:trim(Val))
    end.

app_env_bin(Key) ->
    case application:get_env(workerd_rpc, Key, <<>>) of
        undefined -> <<>>;
        Val -> string:trim(workerd_rpc_config:to_binary(Val))
    end.

map_bin(Map, Keys) ->
    map_bin(Map, Keys, <<>>).

map_bin(_Map, [], Default) ->
    Default;
map_bin(Map, [K | Rest], Default) ->
    case maps:find(K, Map) of
        {ok, V} when V =/= undefined, V =/= null, V =/= <<>>, V =/= "" ->
            string:trim(workerd_rpc_config:to_binary(V));
        _ ->
            map_bin(Map, Rest, Default)
    end.

first_non_empty_bin([]) ->
    <<>>;
first_non_empty_bin([<<>> | Rest]) ->
    first_non_empty_bin(Rest);
first_non_empty_bin([Bin | _]) when is_binary(Bin) ->
    Bin;
first_non_empty_bin([_ | Rest]) ->
    first_non_empty_bin(Rest).

ensure_stats_table() ->
    case ets:whereis(?STATS_TAB) of
        undefined ->
            try
                ets:new(?STATS_TAB, [named_table, public, set, {write_concurrency, true}, {read_concurrency, true}])
            catch
                error:badarg -> ok
            end;
        _ ->
            ok
    end.

stat_inc(Key) ->
    ensure_stats_table(),
    _ = ets:update_counter(?STATS_TAB, Key, {2, 1}, {Key, 0}),
    ok.

stat_get(Key, Default) ->
    case ets:whereis(?STATS_TAB) of
        undefined -> Default;
        _ ->
            case ets:lookup(?STATS_TAB, Key) of
                [{_, Val}] -> Val;
                [] -> Default
            end
    end.
