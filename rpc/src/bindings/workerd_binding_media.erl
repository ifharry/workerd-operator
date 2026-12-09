-module(workerd_binding_media).
-behaviour(workerd_native_binding).

%% Cloudflare Media Transformations binding plugin (docs/BINDINGS_MATRIX.md §2.8).
%%
%% Downstream-required HTTP connector forwarding video/audio transform & probe
%% requests to a configured FFmpeg / Mux / Livepeer / media-transcoder HTTP service.
%%
%% Configuration precedence:
%%   1. Environment variables:
%%        BINDING_MEDIA_ENDPOINT    (required; returns 412 downstream_not_configured when unset)
%%        BINDING_MEDIA_PROVIDER    (optional; default "ffmpeg"; supports ffmpeg | mux | livepeer)
%%        BINDING_MEDIA_API_KEY     (optional; sent as Bearer/Basic Authorization + X-API-Key)
%%        BINDING_MEDIA_TIMEOUT_MS  (optional; default 30000)
%%   2. BINDINGS_CONFIG_JSON -> bindings.media.{endpoint, provider, apiKey, timeout_ms}

-export([
    info/0,
    init/1,
    handle_rpc/3,
    handle_http/5,
    stats/0
]).

-define(STATS_TAB, workerd_binding_media_stats).
-define(DEFAULT_PROVIDER, <<"ffmpeg">>).
-define(DEFAULT_TIMEOUT_MS, 30000).
-define(ALLOWED_MODES, [<<"video">>, <<"frame">>, <<"audio">>, <<"spritesheet">>]).

%%%===================================================================
%%% workerd_native_binding callbacks
%%%===================================================================

info() ->
    Cfg = resolve_config(#{}),
    Endpoint = maps:get(endpoint, Cfg),
    Provider = maps:get(provider, Cfg),
    #{
        key => <<"media">>,
        name => <<"Media Transformations">>,
        wrangler_types => [<<"media">>],
        category => <<"Media">>,
        description => <<"Transform video and audio streams into resized clips, frames, audio tracks, or spritesheets via a downstream media transcoder (FFmpeg / Mux / Livepeer)">>,
        toml_block => <<"[media]">>,
        docs_url => <<"https://developers.cloudflare.com/stream/transform-videos/bindings/">>,
        default_enabled => true,
        methods => [<<"transform">>, <<"probe">>],
        backend => <<"downstream_http">>,
        requires_downstream => true,
        downstream_configured => Endpoint =/= <<>>,
        downstream_provider => Provider,
        downstream_hint => downstream_hint()
    }.

init(_Config) ->
    ensure_stats_table(),
    ok.

stats() ->
    Cfg = resolve_config(#{}),
    Endpoint = maps:get(endpoint, Cfg),
    Provider = maps:get(provider, Cfg),
    Transforms = get_stat(transforms_total),
    Probes = get_stat(probes_total),
    Errors = get_stat(errors_total),
    BytesIn = get_stat(bytes_in_total),
    BytesOut = get_stat(bytes_out_total),
    #{
        <<"resource_count">> => Transforms + Probes,
        <<"transforms_total">> => Transforms,
        <<"probes_total">> => Probes,
        <<"errors_total">> => Errors,
        <<"bytes_in_total">> => BytesIn,
        <<"bytes_out_total">> => BytesOut,
        <<"requires_downstream">> => true,
        <<"downstream_configured">> => Endpoint =/= <<>>,
        <<"downstream_provider">> => Provider,
        <<"downstream_hint">> => downstream_hint()
    }.

%%%===================================================================
%%% RPC Dispatch (POST /rpc/v1/native/media/:op JSON & TCP RPC)
%%%===================================================================

handle_rpc(<<"info">>, _Payload, _Meta) ->
    {ok, info()};

handle_rpc(<<"transform">>, Payload, Meta) ->
    Cfg = resolve_config(Meta),
    case maps:get(endpoint, Cfg) of
        <<>> ->
            bump_stat(errors_total, 1),
            {error, <<"downstream_not_configured">>, downstream_not_configured_msg()};
        _Endpoint ->
            do_rpc_transform(workerd_rpc_config:ensure_map(Payload), Meta, Cfg)
    end;

handle_rpc(<<"probe">>, Payload, Meta) ->
    Cfg = resolve_config(Meta),
    case maps:get(endpoint, Cfg) of
        <<>> ->
            bump_stat(errors_total, 1),
            {error, <<"downstream_not_configured">>, downstream_not_configured_msg()};
        _Endpoint ->
            do_rpc_probe(workerd_rpc_config:ensure_map(Payload), Meta, Cfg)
    end;

handle_rpc(Op, _Payload, _Meta) ->
    OpBin = workerd_rpc_config:to_binary(Op),
    {error, <<"unsupported_op">>, <<"Unsupported media binding operation: ", OpBin/binary>>}.

%%%===================================================================
%%% Binary / Custom HTTP Dispatch (/rpc/v1/native/media/*)
%%%===================================================================

handle_http(<<"GET">>, SubPath, _Headers, _Body, _Meta)
  when SubPath =:= []; SubPath =:= [<<"info">>]; SubPath =:= [<<"health">>] ->
    Info = info(),
    Stats = stats(),
    Body = workerd_rpc_config:json_encode(#{
        <<"ok">> => true,
        <<"binding">> => Info,
        <<"stats">> => Stats
    }),
    {reply, 200, [{<<"Content-Type">>, <<"application/json">>}], Body};

handle_http(<<"POST">>, [<<"transform">>], Headers, Body, Meta) ->
    Cfg = resolve_config(Meta),
    case maps:get(endpoint, Cfg) of
        <<>> ->
            bump_stat(errors_total, 1),
            http_error(412, <<"downstream_not_configured">>, downstream_not_configured_msg());
        _Endpoint ->
            do_http_transform(Headers, Body, Meta, Cfg)
    end;

handle_http(<<"POST">>, [<<"probe">>], Headers, Body, Meta) ->
    Cfg = resolve_config(Meta),
    case maps:get(endpoint, Cfg) of
        <<>> ->
            bump_stat(errors_total, 1),
            http_error(412, <<"downstream_not_configured">>, downstream_not_configured_msg());
        _Endpoint ->
            do_http_probe(Headers, Body, Meta, Cfg)
    end;

handle_http(Method, SubPath, _Headers, _Body, _Meta) ->
    PathBin = iolist_to_binary(lists:join(<<"/">>, SubPath)),
    http_error(
        405,
        <<"method_not_allowed">>,
        <<"Unsupported media endpoint: ", Method/binary, " /rpc/v1/native/media/", PathBin/binary>>
    ).

%%%===================================================================
%%% Transform Implementation
%%%===================================================================

do_rpc_transform(Payload, Meta, Cfg) ->
    Transforms = extract_transforms(Payload),
    Output = normalize_output_opts(maps:get(<<"output">>, Payload, #{})),
    case validate_mode(maps:get(<<"mode">>, Output, <<"video">>)) of
        {error, Code, Msg} ->
            bump_stat(errors_total, 1),
            {error, Code, Msg};
        {ok, Mode} ->
            Output1 = Output#{<<"mode">> => Mode},
            case extract_input(Payload) of
                {error, Code, Msg} ->
                    bump_stat(errors_total, 1),
                    {error, Code, Msg};
                {ok, InputSpec, InBytes} ->
                    bump_stat(bytes_in_total, InBytes),
                    Provider = maps:get(provider, Cfg),
                    Url = transform_url(Provider, maps:get(endpoint, Cfg)),
                    ReqBody = build_transform_json(Provider, InputSpec, Transforms, Output1, Meta),
                    OutCTDefault = infer_content_type(Output1),
                    Headers = build_downstream_headers(Cfg, Meta, Mode, OutCTDefault),
                    case http_post(Url, Headers, "application/json", ReqBody, maps:get(timeout_ms, Cfg)) of
                        {ok, Status, RespHdrs, RespBody} when Status >= 200, Status < 300 ->
                            bump_stat(transforms_total, 1),
                            normalize_transform_rpc_response(RespHdrs, RespBody, Mode, OutCTDefault, Provider);
                        {ok, Status, _RespHdrs, RespBody} ->
                            bump_stat(errors_total, 1),
                            {error, <<"downstream_error">>,
                             format_downstream_http_error(Provider, Status, RespBody)};
                        {error, Reason} ->
                            bump_stat(errors_total, 1),
                            {error, <<"downstream_unreachable">>,
                             format_downstream_net_error(Provider, Reason)}
                    end
            end
    end.

do_http_transform(Headers, Body, Meta, Cfg) ->
    Query = workerd_rpc_config:ensure_map(maps:get(<<"query">>, Meta, #{})),
    Transforms = parse_transforms_header(Headers, Query),
    Output0 = parse_output_header(Headers, Query),
    case validate_mode(maps:get(<<"mode">>, Output0, <<"video">>)) of
        {error, Code, Msg} ->
            bump_stat(errors_total, 1),
            http_error(400, Code, Msg);
        {ok, Mode} ->
            Output = Output0#{<<"mode">> => Mode},
            case byte_size(Body) of
                0 ->
                    bump_stat(errors_total, 1),
                    http_error(400, <<"invalid_request">>, <<"Empty media request body">>);
                InSize ->
                    bump_stat(bytes_in_total, InSize),
                    Provider = maps:get(provider, Cfg),
                    Url = transform_url(Provider, maps:get(endpoint, Cfg)),
                    InCT = binary_header(Headers, <<"content-type">>, <<"application/octet-stream">>),
                    OutCTDefault = infer_content_type(Output),
                    BaseHdrs = build_downstream_headers(Cfg, Meta, Mode, OutCTDefault),
                    {ReqCT, ReqBody, ExtraHdrs} = case Provider of
                        P when P =:= <<"mux">>; P =:= <<"livepeer">> ->
                            InputSpec = #{
                                <<"content_type">> => InCT,
                                <<"data_base64">> => base64:encode(Body)
                            },
                            {"application/json",
                             build_transform_json(Provider, InputSpec, Transforms, Output, Meta),
                             []};
                        _ ->
                            {binary_to_list(InCT),
                             Body,
                             [
                                 {"x-media-transforms", binary_to_list(workerd_rpc_config:json_encode(Transforms))},
                                 {"x-media-output", binary_to_list(workerd_rpc_config:json_encode(Output))}
                             ]}
                    end,
                    case http_post(Url, BaseHdrs ++ ExtraHdrs, ReqCT, ReqBody, maps:get(timeout_ms, Cfg)) of
                        {ok, Status, RespHdrs, RespBody} when Status >= 200, Status < 300 ->
                            bump_stat(transforms_total, 1),
                            build_http_transform_reply(RespHdrs, RespBody, Mode, OutCTDefault, Provider);
                        {ok, Status, _RespHdrs, RespBody} ->
                            bump_stat(errors_total, 1),
                            http_error(502, <<"downstream_error">>,
                                       format_downstream_http_error(Provider, Status, RespBody));
                        {error, Reason} ->
                            bump_stat(errors_total, 1),
                            http_error(502, <<"downstream_unreachable">>,
                                       format_downstream_net_error(Provider, Reason))
                    end
            end
    end.

%%%===================================================================
%%% Probe Implementation
%%%===================================================================

do_rpc_probe(Payload, Meta, Cfg) ->
    Provider = maps:get(provider, Cfg),
    case extract_probe_input(Payload) of
        {error, Code, Msg} ->
            bump_stat(errors_total, 1),
            {error, Code, Msg};
        {ok, {asset_id, AssetId}} ->
            Url = probe_asset_url(Provider, maps:get(endpoint, Cfg), AssetId),
            Headers = build_downstream_headers(Cfg, Meta, <<"probe">>, <<"application/json">>),
            case http_get(Url, Headers, maps:get(timeout_ms, Cfg)) of
                {ok, Status, _RespHdrs, RespBody} when Status >= 200, Status < 300 ->
                    bump_stat(probes_total, 1),
                    normalize_probe_response(RespBody, Provider);
                {ok, Status, _RespHdrs, RespBody} ->
                    bump_stat(errors_total, 1),
                    {error, <<"downstream_error">>,
                     format_downstream_http_error(Provider, Status, RespBody)};
                {error, Reason} ->
                    bump_stat(errors_total, 1),
                    {error, <<"downstream_unreachable">>,
                     format_downstream_net_error(Provider, Reason)}
            end;
        {ok, InputSpec, InBytes} ->
            bump_stat(bytes_in_total, InBytes),
            Url = probe_url(Provider, maps:get(endpoint, Cfg)),
            ReqBody = workerd_rpc_config:json_encode(#{
                <<"provider">> => Provider,
                <<"input">> => InputSpec
            }),
            Headers = build_downstream_headers(Cfg, Meta, <<"probe">>, <<"application/json">>),
            case http_post(Url, Headers, "application/json", ReqBody, maps:get(timeout_ms, Cfg)) of
                {ok, Status, _RespHdrs, RespBody} when Status >= 200, Status < 300 ->
                    bump_stat(probes_total, 1),
                    normalize_probe_response(RespBody, Provider);
                {ok, Status, _RespHdrs, RespBody} ->
                    bump_stat(errors_total, 1),
                    {error, <<"downstream_error">>,
                     format_downstream_http_error(Provider, Status, RespBody)};
                {error, Reason} ->
                    bump_stat(errors_total, 1),
                    {error, <<"downstream_unreachable">>,
                     format_downstream_net_error(Provider, Reason)}
            end
    end.

do_http_probe(Headers, Body, Meta, Cfg) ->
    case byte_size(Body) of
        0 ->
            bump_stat(errors_total, 1),
            http_error(400, <<"invalid_request">>, <<"Empty media probe request body">>);
        InSize ->
            bump_stat(bytes_in_total, InSize),
            Provider = maps:get(provider, Cfg),
            Url = probe_url(Provider, maps:get(endpoint, Cfg)),
            InCT = binary_header(Headers, <<"content-type">>, <<"application/octet-stream">>),
            BaseHdrs = build_downstream_headers(Cfg, Meta, <<"probe">>, <<"application/json">>),
            case http_post(Url, BaseHdrs, binary_to_list(InCT), Body, maps:get(timeout_ms, Cfg)) of
                {ok, Status, _RespHdrs, RespBody} when Status >= 200, Status < 300 ->
                    bump_stat(probes_total, 1),
                    {ok, ProbeMap} = normalize_probe_response(RespBody, Provider),
                    ReplyBody = workerd_rpc_config:json_encode(#{<<"ok">> => true, <<"result">> => ProbeMap}),
                    {reply, 200, [{<<"Content-Type">>, <<"application/json">>}], ReplyBody};
                {ok, Status, _RespHdrs, RespBody} ->
                    bump_stat(errors_total, 1),
                    http_error(502, <<"downstream_error">>,
                               format_downstream_http_error(Provider, Status, RespBody));
                {error, Reason} ->
                    bump_stat(errors_total, 1),
                    http_error(502, <<"downstream_unreachable">>,
                               format_downstream_net_error(Provider, Reason))
            end
    end.

%%%===================================================================
%%% Downstream URL, Auth & Payload Builders
%%%===================================================================

transform_url(<<"mux">>, Endpoint) ->
    append_path(Endpoint, <<"/video/v1/assets">>);
transform_url(<<"livepeer">>, Endpoint) ->
    append_path(Endpoint, <<"/asset/transcode">>);
transform_url(_Provider, Endpoint) ->
    case binary_suffix(Endpoint, <<"/transform">>) of
        true -> binary_to_list(Endpoint);
        false -> append_path(Endpoint, <<"/transform">>)
    end.

probe_url(<<"mux">>, Endpoint) ->
    append_path(Endpoint, <<"/video/v1/assets/probe">>);
probe_url(<<"livepeer">>, Endpoint) ->
    append_path(Endpoint, <<"/asset/probe">>);
probe_url(_Provider, Endpoint) ->
    case binary_suffix(Endpoint, <<"/probe">>) of
        true -> binary_to_list(Endpoint);
        false -> append_path(Endpoint, <<"/probe">>)
    end.

probe_asset_url(<<"mux">>, Endpoint, AssetId) ->
    append_path(Endpoint, <<"/video/v1/assets/", AssetId/binary>>);
probe_asset_url(<<"livepeer">>, Endpoint, AssetId) ->
    append_path(Endpoint, <<"/asset/", AssetId/binary>>);
probe_asset_url(_Provider, Endpoint, AssetId) ->
    append_path(Endpoint, <<"/probe/", AssetId/binary>>).

append_path(Endpoint, Suffix) ->
    Trimmed = string:trim(Endpoint, trailing, "/"),
    binary_to_list(<<Trimmed/binary, Suffix/binary>>).

binary_suffix(Bin, Suffix) ->
    Len = byte_size(Bin),
    SufLen = byte_size(Suffix),
    Len >= SufLen andalso binary:part(Bin, Len - SufLen, SufLen) =:= Suffix.

build_transform_json(<<"mux">>, InputSpec, Transforms, Output, Meta) ->
    InputEntry = case maps:get(<<"source_url">>, InputSpec, <<>>) of
        <<>> -> InputSpec;
        Url -> #{<<"url">> => Url}
    end,
    workerd_rpc_config:json_encode(#{
        <<"input">> => [InputEntry],
        <<"playback_policy">> => [<<"public">>],
        <<"transforms">> => Transforms,
        <<"output">> => Output,
        <<"passthrough">> => maps:get(<<"worker">>, Meta, <<>>)
    });
build_transform_json(Provider, InputSpec, Transforms, Output, Meta) ->
    workerd_rpc_config:json_encode(#{
        <<"provider">> => Provider,
        <<"input">> => InputSpec,
        <<"transforms">> => Transforms,
        <<"output">> => Output,
        <<"worker">> => maps:get(<<"worker">>, Meta, <<>>)
    }).

build_downstream_headers(Cfg, Meta, Mode, AcceptCT) ->
    Provider = maps:get(provider, Cfg),
    ApiKey = maps:get(api_key, Cfg),
    Worker = workerd_rpc_config:to_binary(maps:get(<<"worker">>, Meta, <<>>)),
    AuthHdrs = build_auth_headers(Provider, ApiKey),
    BaseHdrs = [
        {"accept", binary_to_list(AcceptCT) ++ ", application/json"},
        {"x-media-provider", binary_to_list(Provider)},
        {"x-media-mode", binary_to_list(Mode)}
    ],
    WorkerHdrs = case Worker of
        <<>> -> [];
        _ -> [{"x-workerd-worker", binary_to_list(Worker)}]
    end,
    AuthHdrs ++ BaseHdrs ++ WorkerHdrs.

build_auth_headers(_Provider, <<>>) ->
    [];
build_auth_headers(<<"mux">>, ApiKey) ->
    case binary:match(ApiKey, <<":">>) of
        nomatch ->
            [{"authorization", "Bearer " ++ binary_to_list(ApiKey)}];
        _ ->
            Basic = base64:encode(ApiKey),
            [{"authorization", "Basic " ++ binary_to_list(Basic)}]
    end;
build_auth_headers(_Provider, ApiKey) ->
    KeyStr = binary_to_list(ApiKey),
    [
        {"authorization", "Bearer " ++ KeyStr},
        {"x-api-key", KeyStr}
    ].

%%%===================================================================
%%% Response Normalization
%%%===================================================================

normalize_transform_rpc_response(RespHdrs, RespBody, Mode, OutCTDefault, Provider) ->
    RespCT = resp_header_val(RespHdrs, "content-type", OutCTDefault),
    case is_json_content_type(RespCT) of
        true ->
            case workerd_rpc_config:json_decode(RespBody) of
                {ok, Map} when is_map(Map) ->
                    DataB64 = pick_first_bin(Map, [<<"data_base64">>, <<"media_base64">>, <<"output_base64">>]),
                    OutCT = case pick_first_bin(Map, [<<"content_type">>, <<"contentType">>]) of
                        <<>> -> OutCTDefault;
                        CT -> CT
                    end,
                    Size = case DataB64 of
                        <<>> ->
                            workerd_rpc_config:to_integer(maps:get(<<"size">>, Map, byte_size(RespBody)), byte_size(RespBody));
                        B64 ->
                            decoded_b64_size(B64)
                    end,
                    bump_stat(bytes_out_total, Size),
                    Base = #{
                        <<"content_type">> => OutCT,
                        <<"size">> => Size,
                        <<"mode">> => Mode,
                        <<"provider">> => Provider,
                        <<"metadata">> => maps:get(<<"metadata">>, Map, extract_resp_meta(RespHdrs))
                    },
                    WithData = case DataB64 of
                        <<>> -> maps:merge(Map, Base);
                        _ -> Base#{<<"data_base64">> => DataB64}
                    end,
                    {ok, WithData};
                _ ->
                    bump_stat(bytes_out_total, byte_size(RespBody)),
                    {ok, #{
                        <<"data_base64">> => base64:encode(RespBody),
                        <<"content_type">> => OutCTDefault,
                        <<"size">> => byte_size(RespBody),
                        <<"mode">> => Mode,
                        <<"provider">> => Provider,
                        <<"metadata">> => extract_resp_meta(RespHdrs)
                    }}
            end;
        false ->
            OutCT = case RespCT of
                <<>> -> OutCTDefault;
                <<"application/octet-stream">> -> OutCTDefault;
                Other -> Other
            end,
            bump_stat(bytes_out_total, byte_size(RespBody)),
            {ok, #{
                <<"data_base64">> => base64:encode(RespBody),
                <<"content_type">> => OutCT,
                <<"size">> => byte_size(RespBody),
                <<"mode">> => Mode,
                <<"provider">> => Provider,
                <<"metadata">> => extract_resp_meta(RespHdrs)
            }}
    end.

build_http_transform_reply(RespHdrs, RespBody, Mode, OutCTDefault, Provider) ->
    RespCT = resp_header_val(RespHdrs, "content-type", OutCTDefault),
    case is_json_content_type(RespCT) of
        true ->
            case workerd_rpc_config:json_decode(RespBody) of
                {ok, Map} when is_map(Map) ->
                    case pick_first_bin(Map, [<<"data_base64">>, <<"media_base64">>, <<"output_base64">>]) of
                        <<>> ->
                            bump_stat(bytes_out_total, byte_size(RespBody)),
                            {reply, 200,
                             [
                                 {<<"Content-Type">>, <<"application/json">>},
                                 {<<"X-Media-Provider">>, Provider},
                                 {<<"X-Media-Mode">>, Mode}
                             ],
                             RespBody};
                        B64 ->
                            case safe_b64_decode(B64) of
                                {ok, Bin} ->
                                    OutCT = case pick_first_bin(Map, [<<"content_type">>, <<"contentType">>]) of
                                        <<>> -> OutCTDefault;
                                        CT -> CT
                                    end,
                                    bump_stat(bytes_out_total, byte_size(Bin)),
                                    {reply, 200,
                                     [
                                         {<<"Content-Type">>, OutCT},
                                         {<<"X-Media-Provider">>, Provider},
                                         {<<"X-Media-Mode">>, Mode}
                                     ],
                                     Bin};
                                error ->
                                    bump_stat(bytes_out_total, byte_size(RespBody)),
                                    {reply, 200, [{<<"Content-Type">>, <<"application/json">>}], RespBody}
                            end
                    end;
                _ ->
                    bump_stat(bytes_out_total, byte_size(RespBody)),
                    {reply, 200,
                     [
                         {<<"Content-Type">>, OutCTDefault},
                         {<<"X-Media-Provider">>, Provider},
                         {<<"X-Media-Mode">>, Mode}
                     ],
                     RespBody}
            end;
        false ->
            OutCT = case RespCT of
                <<>> -> OutCTDefault;
                <<"application/octet-stream">> -> OutCTDefault;
                Other -> Other
            end,
            bump_stat(bytes_out_total, byte_size(RespBody)),
            {reply, 200,
             [
                 {<<"Content-Type">>, OutCT},
                 {<<"X-Media-Provider">>, Provider},
                 {<<"X-Media-Mode">>, Mode}
             ],
             RespBody}
    end.

normalize_probe_response(RespBody, Provider) ->
    case workerd_rpc_config:json_decode(RespBody) of
        {ok, Map} when is_map(Map) ->
            {ok, Map#{<<"provider">> => Provider}};
        _ ->
            {ok, #{<<"provider">> => Provider, <<"raw">> => RespBody}}
    end.

extract_resp_meta(RespHdrs) ->
    lists:foldl(
        fun({K, V}, Acc) ->
            KL = string:lowercase(K),
            case lists:prefix("x-media-", KL) of
                true ->
                    KeyBin = list_to_binary(lists:nthtail(8, KL)),
                    Acc#{KeyBin => workerd_rpc_config:to_binary(V)};
                false ->
                    Acc
            end
        end,
        #{},
        RespHdrs
    ).

%%%===================================================================
%%% Input, Transform & Output Parsing
%%%===================================================================

extract_input(Payload) ->
    Nested = workerd_rpc_config:ensure_map(maps:get(<<"input">>, Payload, #{})),
    CT = case pick_first_bin(Payload, [<<"content_type">>, <<"input_content_type">>]) of
        <<>> ->
            case pick_first_bin(Nested, [<<"content_type">>, <<"contentType">>]) of
                <<>> -> <<"application/octet-stream">>;
                V -> V
            end;
        V -> V
    end,
    DataB64 = case pick_first_bin(Payload, [<<"media_base64">>, <<"input_base64">>, <<"data_base64">>, <<"data">>]) of
        <<>> -> pick_first_bin(Nested, [<<"data_base64">>, <<"media_base64">>, <<"data">>]);
        V2 -> V2
    end,
    SourceUrl = case pick_first_bin(Payload, [<<"source_url">>, <<"url">>, <<"input_url">>]) of
        <<>> -> pick_first_bin(Nested, [<<"source_url">>, <<"url">>]);
        V3 -> V3
    end,
    case {DataB64, SourceUrl} of
        {<<>>, <<>>} ->
            {error, <<"invalid_request">>, <<"Missing media input: provide media_base64 or source_url">>};
        {B64, <<>>} ->
            case safe_b64_decode(B64) of
                {ok, RawBin} ->
                    {ok, #{<<"content_type">> => CT, <<"data_base64">> => B64}, byte_size(RawBin)};
                error ->
                    {error, <<"invalid_input">>, <<"Invalid base64 media payload">>}
            end;
        {<<>>, Url} ->
            {ok, #{<<"content_type">> => CT, <<"source_url">> => Url}, 0};
        {B64, Url} ->
            case safe_b64_decode(B64) of
                {ok, RawBin} ->
                    {ok, #{<<"content_type">> => CT, <<"data_base64">> => B64, <<"source_url">> => Url}, byte_size(RawBin)};
                error ->
                    {error, <<"invalid_input">>, <<"Invalid base64 media payload">>}
            end
    end.

extract_probe_input(Payload) ->
    case pick_first_bin(Payload, [<<"asset_id">>, <<"assetId">>, <<"id">>]) of
        <<>> ->
            extract_input(Payload);
        AssetId ->
            case extract_input(Payload) of
                {ok, _, _} = Ok -> Ok;
                {error, _, _} -> {ok, {asset_id, AssetId}}
            end
    end.

extract_transforms(Payload) ->
    case maps:get(<<"transforms">>, Payload, undefined) of
        L when is_list(L) ->
            [workerd_rpc_config:ensure_map(T) || T <- L, is_map(T)];
        M when is_map(M) ->
            [M];
        _ ->
            case maps:get(<<"transform">>, Payload, undefined) of
                M2 when is_map(M2) -> [M2];
                L2 when is_list(L2) -> [workerd_rpc_config:ensure_map(T) || T <- L2, is_map(T)];
                _ -> []
            end
    end.

normalize_output_opts(Map) when is_map(Map) ->
    Map;
normalize_output_opts(_) ->
    #{}.

validate_mode(RawMode) ->
    Mode = string:lowercase(string:trim(workerd_rpc_config:to_binary(RawMode))),
    case lists:member(Mode, ?ALLOWED_MODES) of
        true ->
            {ok, Mode};
        false ->
            {error, <<"invalid_output_mode">>,
             <<"Invalid output mode '", Mode/binary, "'. Expected one of: video, frame, audio, spritesheet">>}
    end.

parse_transforms_header(Headers, Query) ->
    case binary_header(Headers, <<"x-media-transforms">>, <<>>) of
        <<>> ->
            case binary_header(Headers, <<"x-media-transform">>, <<>>) of
                <<>> -> transforms_from_query(Query);
                RawSingle -> decode_transforms_json(RawSingle)
            end;
        Raw ->
            decode_transforms_json(Raw)
    end.

decode_transforms_json(Raw) ->
    case workerd_rpc_config:json_decode(Raw) of
        {ok, L} when is_list(L) -> [T || T <- L, is_map(T)];
        {ok, M} when is_map(M) -> [M];
        _ -> []
    end.

transforms_from_query(Query) ->
    Step0 = #{},
    Step1 = maybe_put_int(<<"width">>, maps:get(<<"width">>, Query, undefined), Step0),
    Step2 = maybe_put_int(<<"height">>, maps:get(<<"height">>, Query, undefined), Step1),
    Step3 = case maps:get(<<"fit">>, Query, <<>>) of
        <<>> -> Step2;
        Fit -> Step2#{<<"fit">> => workerd_rpc_config:to_binary(Fit)}
    end,
    case map_size(Step3) of
        0 -> [];
        _ -> [Step3]
    end.

parse_output_header(Headers, Query) ->
    FromHdr = case binary_header(Headers, <<"x-media-output">>, <<>>) of
        <<>> -> #{};
        Raw ->
            case workerd_rpc_config:json_decode(Raw) of
                {ok, M} when is_map(M) -> M;
                _ -> #{}
            end
    end,
    FromQuery = lists:foldl(
        fun(Key, Acc) ->
            case maps:get(Key, Query, <<>>) of
                <<>> -> Acc;
                Val -> Acc#{Key => workerd_rpc_config:to_binary(Val)}
            end
        end,
        #{},
        [<<"mode">>, <<"format">>, <<"time">>, <<"duration">>, <<"quality">>]
    ),
    maps:merge(FromQuery, FromHdr).

infer_content_type(Output) ->
    Mode = string:lowercase(string:trim(workerd_rpc_config:to_binary(maps:get(<<"mode">>, Output, <<"video">>)))),
    Format = string:lowercase(string:trim(workerd_rpc_config:to_binary(maps:get(<<"format">>, Output, <<>>)))),
    infer_content_type(Mode, Format).

infer_content_type(<<"frame">>, <<"png">>) -> <<"image/png">>;
infer_content_type(<<"frame">>, <<"webp">>) -> <<"image/webp">>;
infer_content_type(<<"frame">>, _) -> <<"image/jpeg">>;
infer_content_type(<<"spritesheet">>, <<"png">>) -> <<"image/png">>;
infer_content_type(<<"spritesheet">>, <<"webp">>) -> <<"image/webp">>;
infer_content_type(<<"spritesheet">>, _) -> <<"image/jpeg">>;
infer_content_type(<<"audio">>, <<"mp3">>) -> <<"audio/mpeg">>;
infer_content_type(<<"audio">>, <<"wav">>) -> <<"audio/wav">>;
infer_content_type(<<"audio">>, <<"ogg">>) -> <<"audio/ogg">>;
infer_content_type(<<"audio">>, <<"aac">>) -> <<"audio/aac">>;
infer_content_type(<<"audio">>, _) -> <<"audio/mp4">>;
infer_content_type(_, <<"webm">>) -> <<"video/webm">>;
infer_content_type(_, <<"mov">>) -> <<"video/quicktime">>;
infer_content_type(_, <<"hls">>) -> <<"application/vnd.apple.mpegurl">>;
infer_content_type(_, <<"m3u8">>) -> <<"application/vnd.apple.mpegurl">>;
infer_content_type(_, _) -> <<"video/mp4">>.

%%%===================================================================
%%% Configuration Resolution
%%%===================================================================

resolve_config(Meta) ->
    BaseCfg = workerd_rpc_config:binding_config(<<"media">>),
    MetaCfg = workerd_rpc_config:ensure_map(maps:get(<<"config">>, Meta, #{})),
    Merged = maps:merge(BaseCfg, MetaCfg),
    Endpoint0 = case first_env(["BINDING_MEDIA_ENDPOINT"]) of
        undefined -> pick_first_bin(Merged, [<<"endpoint">>, <<"baseUrl">>, <<"base_url">>, <<"url">>]);
        Val -> list_to_binary(Val)
    end,
    Endpoint = string:trim(string:trim(Endpoint0), trailing, "/"),
    Provider0 = case first_env(["BINDING_MEDIA_PROVIDER"]) of
        undefined -> pick_first_bin(Merged, [<<"provider">>]);
        PVal -> list_to_binary(PVal)
    end,
    Provider = case string:lowercase(string:trim(Provider0)) of
        <<>> -> ?DEFAULT_PROVIDER;
        P -> P
    end,
    ApiKey = case first_env(["BINDING_MEDIA_API_KEY"]) of
        undefined -> pick_first_bin(Merged, [<<"apiKey">>, <<"api_key">>, <<"token">>]);
        KVal -> list_to_binary(KVal)
    end,
    TimeoutMs = case first_env(["BINDING_MEDIA_TIMEOUT_MS"]) of
        undefined ->
            RawT = maps:get(<<"timeout_ms">>, Merged, maps:get(<<"timeoutMs">>, Merged, ?DEFAULT_TIMEOUT_MS)),
            max(500, workerd_rpc_config:to_integer(RawT, ?DEFAULT_TIMEOUT_MS));
        TVal ->
            max(500, workerd_rpc_config:to_integer(TVal, ?DEFAULT_TIMEOUT_MS))
    end,
    #{
        endpoint => Endpoint,
        provider => Provider,
        api_key => ApiKey,
        timeout_ms => TimeoutMs
    }.

downstream_hint() ->
    <<"Configure Helm values bindings.media.endpoint (and optional bindings.media.provider / bindings.media.apiKeySecretRef) or set BINDING_MEDIA_ENDPOINT (plus optional BINDING_MEDIA_PROVIDER=ffmpeg|mux|livepeer and BINDING_MEDIA_API_KEY).">>.

downstream_not_configured_msg() ->
    <<"Media Transformations downstream service is not configured. ", (downstream_hint())/binary>>.

%%%===================================================================
%%% HTTP Client & Utility Helpers
%%%===================================================================

http_post(Url, Headers, ContentType, Body, TimeoutMs) ->
    ensure_httpc(),
    HttpOpts = [{timeout, TimeoutMs}, {connect_timeout, min(TimeoutMs, 10000)}],
    case httpc:request(post, {Url, Headers, ContentType, Body}, HttpOpts, [{body_format, binary}]) of
        {ok, {{_, Status, _}, RespHdrs, RespBody}} ->
            {ok, Status, RespHdrs, RespBody};
        {error, Reason} ->
            {error, Reason}
    end.

http_get(Url, Headers, TimeoutMs) ->
    ensure_httpc(),
    HttpOpts = [{timeout, TimeoutMs}, {connect_timeout, min(TimeoutMs, 10000)}],
    case httpc:request(get, {Url, Headers}, HttpOpts, [{body_format, binary}]) of
        {ok, {{_, Status, _}, RespHdrs, RespBody}} ->
            {ok, Status, RespHdrs, RespBody};
        {error, Reason} ->
            {error, Reason}
    end.

ensure_httpc() ->
    _ = application:ensure_all_started(inets),
    _ = application:ensure_all_started(ssl),
    ok.

http_error(Status, Code, Msg) ->
    Body = workerd_rpc_config:json_encode(#{
        <<"ok">> => false,
        <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}
    }),
    {reply, Status, [{<<"Content-Type">>, <<"application/json">>}], Body}.

format_downstream_http_error(Provider, Status, RespBody) ->
    Snippet = case byte_size(RespBody) > 256 of
        true -> <<(binary:part(RespBody, 0, 256))/binary, "...">>;
        false -> RespBody
    end,
    StatusBin = integer_to_binary(Status),
    <<"Downstream media service (", Provider/binary, ") returned HTTP ", StatusBin/binary, ": ", Snippet/binary>>.

format_downstream_net_error(Provider, Reason) ->
    ReasonBin = workerd_rpc_config:to_binary(Reason),
    <<"Failed to reach downstream media service (", Provider/binary, "): ", ReasonBin/binary>>.

resp_header_val([], _Name, Default) ->
    Default;
resp_header_val([{K, V} | Rest], Name, Default) ->
    case string:lowercase(K) =:= Name of
        true -> string:trim(workerd_rpc_config:to_binary(V));
        false -> resp_header_val(Rest, Name, Default)
    end.

binary_header(Headers, Key, Default) when is_map(Headers) ->
    case maps:get(Key, Headers, <<>>) of
        <<>> -> Default;
        Val -> string:trim(workerd_rpc_config:to_binary(Val))
    end;
binary_header(_, _, Default) ->
    Default.

is_json_content_type(CT) ->
    binary:match(string:lowercase(CT), <<"json">>) =/= nomatch.

safe_b64_decode(Bin) ->
    try
        {ok, base64:decode(Bin)}
    catch
        _:_ -> error
    end.

decoded_b64_size(B64) ->
    case safe_b64_decode(B64) of
        {ok, Bin} -> byte_size(Bin);
        error -> byte_size(B64)
    end.

pick_first_bin(_Map, []) ->
    <<>>;
pick_first_bin(Map, [K | Rest]) ->
    case maps:get(K, Map, undefined) of
        undefined -> pick_first_bin(Map, Rest);
        null -> pick_first_bin(Map, Rest);
        <<>> -> pick_first_bin(Map, Rest);
        "" -> pick_first_bin(Map, Rest);
        Val -> string:trim(workerd_rpc_config:to_binary(Val))
    end.

maybe_put_int(_Key, undefined, Acc) ->
    Acc;
maybe_put_int(_Key, <<>>, Acc) ->
    Acc;
maybe_put_int(Key, Val, Acc) ->
    case workerd_rpc_config:to_integer(Val, -1) of
        N when N > 0 -> Acc#{Key => N};
        _ -> Acc
    end.

first_env([]) ->
    undefined;
first_env([Key | Rest]) ->
    case os:getenv(Key) of
        false -> first_env(Rest);
        "" -> first_env(Rest);
        Val ->
            case string:trim(Val) of
                "" -> first_env(Rest);
                Trimmed -> Trimmed
            end
    end.

ensure_stats_table() ->
    case ets:whereis(?STATS_TAB) of
        undefined ->
            try
                ets:new(?STATS_TAB, [named_table, public, set, {write_concurrency, true}, {read_concurrency, true}]),
                ok
            catch
                error:badarg -> ok
            end;
        _ ->
            ok
    end.

bump_stat(Key, Delta) when is_integer(Delta), Delta >= 0 ->
    case ets:whereis(?STATS_TAB) of
        undefined -> ok;
        _ ->
            _ = ets:update_counter(?STATS_TAB, Key, {2, Delta}, {Key, 0}),
            ok
    end;
bump_stat(_, _) ->
    ok.

get_stat(Key) ->
    case ets:whereis(?STATS_TAB) of
        undefined -> 0;
        _ ->
            case ets:lookup(?STATS_TAB, Key) of
                [{_, N}] -> N;
                [] -> 0
            end
    end.
