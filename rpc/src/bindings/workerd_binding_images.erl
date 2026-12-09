-module(workerd_binding_images).
-behaviour(workerd_native_binding).

%% Cloudflare Workers Images Binding (`[images]`, type: `images`)
%% Real downstream HTTP connector for imgproxy / Thumbor / Imaginary / sharp HTTP services.
%% Docs: https://developers.cloudflare.com/images/optimization/binding/

-export([
    info/0,
    init/1,
    handle_rpc/3,
    handle_http/5,
    stats/0
]).

-define(DEFAULT_PROVIDER, <<"imgproxy">>).
-define(DEFAULT_TIMEOUT_MS, 15000).
-define(STATS_TAB, workerd_binding_images_stats).

%%%===================================================================
%%% workerd_native_binding Callbacks
%%%===================================================================

info() ->
    Cfg = resolve_downstream_config(#{}),
    #{
        key => <<"images">>,
        name => <<"Images">>,
        wrangler_types => [<<"images">>],
        category => <<"Media">>,
        description => <<"Inspect image dimensions/format and run fluent resize, draw, and format conversion pipelines">>,
        toml_block => <<"[images]">>,
        docs_url => <<"https://developers.cloudflare.com/images/optimization/binding/">>,
        default_enabled => true,
        methods => [<<"info">>, <<"transform">>],
        backend => <<"downstream_http">>,
        requires_downstream => true,
        downstream_configured => is_configured(Cfg),
        downstream_provider => maps:get(provider, Cfg),
        downstream_hint => downstream_hint()
    }.

init(_Config) ->
    ensure_stats_table(),
    ok.

stats() ->
    Cfg = resolve_downstream_config(#{}),
    Configured = is_configured(Cfg),
    #{
        <<"requires_downstream">> => true,
        <<"downstream_configured">> => Configured,
        <<"downstream_provider">> => maps:get(provider, Cfg),
        <<"downstream_hint">> => downstream_hint(),
        <<"resource_count">> => case Configured of true -> 1; false -> 0 end,
        <<"info_calls">> => get_counter(info_calls),
        <<"transform_calls">> => get_counter(transform_calls),
        <<"downstream_errors">> => get_counter(downstream_errors)
    }.

handle_rpc(<<"info">>, Payload, Meta) ->
    Cfg = resolve_downstream_config(Meta),
    case is_configured(Cfg) of
        false ->
            downstream_not_configured_error();
        true ->
            bump_counter(info_calls),
            do_info(workerd_rpc_config:ensure_map(Payload), Meta, Cfg)
    end;

handle_rpc(<<"transform">>, Payload, Meta) ->
    Cfg = resolve_downstream_config(Meta),
    case is_configured(Cfg) of
        false ->
            downstream_not_configured_error();
        true ->
            bump_counter(transform_calls),
            do_transform(workerd_rpc_config:ensure_map(Payload), Meta, Cfg)
    end;

handle_rpc(Op, _Payload, _Meta) ->
    OpBin = workerd_rpc_config:to_binary(Op),
    {error, <<"unsupported_op">>, <<"Images binding does not support op '", OpBin/binary, "'">>}.

handle_http(<<"GET">>, [], _Headers, _Body, _Meta) ->
    json_http_reply(200, #{<<"ok">> => true, <<"binding">> => info(), <<"stats">> => stats()});
handle_http(<<"GET">>, [<<"status">>], _Headers, _Body, _Meta) ->
    json_http_reply(200, #{<<"ok">> => true, <<"binding">> => info(), <<"stats">> => stats()});

handle_http(<<"POST">>, [<<"info">>], Headers, Body, Meta) ->
    ContentType = detect_content_type(maps:get(<<"content-type">>, Headers, <<>>), Body),
    Payload = #{
        <<"image_base64">> => base64:encode(Body),
        <<"content_type">> => ContentType
    },
    case handle_rpc(<<"info">>, Payload, Meta) of
        {ok, Result} ->
            json_http_reply(200, #{<<"ok">> => true, <<"result">> => Result});
        {error, Code, Msg} ->
            error_http_reply(Code, Msg)
    end;

handle_http(<<"POST">>, [<<"transform">>], Headers, Body, Meta) ->
    ContentType = detect_content_type(maps:get(<<"content-type">>, Headers, <<>>), Body),
    OptsMap = parse_http_transform_opts(Headers, Meta),
    Payload = OptsMap#{
        <<"image_base64">> => base64:encode(Body),
        <<"content_type">> => ContentType
    },
    case handle_rpc(<<"transform">>, Payload, Meta) of
        {ok, #{<<"image_base64">> := OutB64} = Result} ->
            OutBytes = base64:decode(OutB64),
            OutCT = maps:get(<<"content_type">>, Result, <<"application/octet-stream">>),
            {reply, 200, [
                {<<"Content-Type">>, OutCT},
                {<<"X-Images-Provider">>, maps:get(<<"provider">>, Result, ?DEFAULT_PROVIDER)}
            ], OutBytes};
        {ok, Result} ->
            json_http_reply(200, #{<<"ok">> => true, <<"result">> => Result});
        {error, Code, Msg} ->
            error_http_reply(Code, Msg)
    end;

handle_http(Method, SubPath, _Headers, _Body, _Meta) ->
    Joined = iolist_to_binary(lists:join(<<"/">>, SubPath)),
    error_http_reply(
        <<"method_not_allowed">>,
        <<"Unsupported HTTP request ", Method/binary, " /rpc/v1/native/images/", Joined/binary,
          ". Use POST /rpc/v1/native/images/info or POST /rpc/v1/native/images/transform.">>
    ).

%%%===================================================================
%%% Downstream Config Resolution
%%%===================================================================

resolve_downstream_config(Meta) ->
    MetaCfg = workerd_rpc_config:ensure_map(maps:get(<<"config">>, Meta, #{})),
    AppCfg = workerd_rpc_config:binding_config(<<"images">>),
    MergedCfg = maps:merge(AppCfg, MetaCfg),

    Endpoint0 = case first_non_empty_env(["BINDING_IMAGES_ENDPOINT"]) of
        undefined ->
            pick_bin(MergedCfg, [<<"endpoint">>, <<"url">>, <<"baseUrl">>, <<"base_url">>], <<>>);
        EnvEp ->
            list_to_binary(EnvEp)
    end,
    Endpoint = string:trim(string:trim(Endpoint0), trailing, "/"),

    Provider0 = case first_non_empty_env(["BINDING_IMAGES_PROVIDER"]) of
        undefined ->
            pick_bin(MergedCfg, [<<"provider">>], ?DEFAULT_PROVIDER);
        EnvProv ->
            list_to_binary(EnvProv)
    end,
    Provider = case string:lowercase(string:trim(Provider0)) of
        <<>> -> ?DEFAULT_PROVIDER;
        P -> P
    end,

    ApiKey = case first_non_empty_env(["BINDING_IMAGES_API_KEY"]) of
        undefined ->
            pick_bin(MergedCfg, [<<"apiKey">>, <<"api_key">>, <<"token">>], <<>>);
        EnvKey ->
            list_to_binary(EnvKey)
    end,

    TimeoutMs = case first_non_empty_env(["BINDING_IMAGES_TIMEOUT_MS"]) of
        undefined ->
            max(200, workerd_rpc_config:to_integer(
                pick_val(MergedCfg, [<<"timeout_ms">>, <<"timeoutMs">>], ?DEFAULT_TIMEOUT_MS),
                ?DEFAULT_TIMEOUT_MS
            ));
        EnvT ->
            max(200, workerd_rpc_config:to_integer(EnvT, ?DEFAULT_TIMEOUT_MS))
    end,

    InsecureTls = case first_non_empty_env(["BINDING_IMAGES_INSECURE_TLS"]) of
        undefined ->
            maps:get(<<"insecureTls">>, MergedCfg, maps:get(<<"insecure_tls">>, MergedCfg, false)) =:= true;
        "true" -> true;
        "1" -> true;
        _ -> false
    end,

    #{
        endpoint => Endpoint,
        provider => Provider,
        api_key => ApiKey,
        timeout_ms => TimeoutMs,
        insecure_tls => InsecureTls
    }.

is_configured(#{endpoint := Endpoint}) ->
    Endpoint =/= <<>>.

downstream_hint() ->
    <<"Configure Helm bindings.images.endpoint (or env BINDING_IMAGES_ENDPOINT) and optional BINDING_IMAGES_PROVIDER (imgproxy|thumbor|imaginary|sharp) + BINDING_IMAGES_API_KEY">>.

downstream_not_configured_error() ->
    {error, <<"downstream_not_configured">>,
     <<"Images binding requires a configured downstream image service (imgproxy / Thumbor / Imaginary / sharp). ",
       (downstream_hint())/binary>>}.

%%%===================================================================
%%% Info Operation
%%%===================================================================

do_info(Payload, Meta, #{provider := Provider, endpoint := Endpoint} = Cfg) ->
    case extract_image_input(Payload) of
        {error, Code, Msg} ->
            {error, Code, Msg};
        {ok, #{kind := bytes, bytes := ImgBytes, base64 := ImgB64, content_type := CT}} ->
            case Provider of
                <<"imaginary">> ->
                    call_imaginary_info(Endpoint, ImgBytes, CT, Cfg);
                _ ->
                    ReqBody = workerd_rpc_config:json_encode(#{
                        <<"provider">> => Provider,
                        <<"image_base64">> => ImgB64,
                        <<"content_type">> => CT,
                        <<"worker">> => maps:get(<<"worker">>, Meta, <<"unknown">>),
                        <<"namespace">> => maps:get(<<"namespace">>, Meta, <<"default">>)
                    }),
                    Url = <<Endpoint/binary, "/info">>,
                    Headers = downstream_headers(Cfg, [
                        {"content-type", "application/json"},
                        {"accept", "application/json"}
                    ]),
                    case http_post(Url, Headers, "application/json", ReqBody, Cfg) of
                        {ok, Status, _RespHdrs, RespBody} when Status >= 200, Status < 300 ->
                            normalize_info_response(RespBody, CT, byte_size(ImgBytes), Provider);
                        {ok, Status, _RespHdrs, RespBody} ->
                            downstream_status_error(<<"info">>, Status, RespBody);
                        {error, Reason} ->
                            downstream_transport_error(<<"info">>, Endpoint, Reason)
                    end
            end;
        {ok, #{kind := url, url := ImageUrl, content_type := CT}} ->
            case Provider of
                <<"thumbor">> ->
                    Url = <<Endpoint/binary, "/unsafe/meta/", (uri_string:quote(ImageUrl))/binary>>,
                    Headers = downstream_headers(Cfg, [{"accept", "application/json"}]),
                    case http_get(Url, Headers, Cfg) of
                        {ok, Status, _RespHdrs, RespBody} when Status >= 200, Status < 300 ->
                            normalize_info_response(RespBody, CT, undefined, Provider);
                        {ok, Status, _RespHdrs, RespBody} ->
                            downstream_status_error(<<"info">>, Status, RespBody);
                        {error, Reason} ->
                            downstream_transport_error(<<"info">>, Endpoint, Reason)
                    end;
                <<"imgproxy">> ->
                    Url = <<Endpoint/binary, "/insecure/info/plain/", ImageUrl/binary>>,
                    Headers = downstream_headers(Cfg, [{"accept", "application/json"}]),
                    case http_get(Url, Headers, Cfg) of
                        {ok, Status, _RespHdrs, RespBody} when Status >= 200, Status < 300 ->
                            normalize_info_response(RespBody, CT, undefined, Provider);
                        {ok, Status, _RespHdrs, RespBody} ->
                            downstream_status_error(<<"info">>, Status, RespBody);
                        {error, Reason} ->
                            downstream_transport_error(<<"info">>, Endpoint, Reason)
                    end;
                _ ->
                    ReqBody = workerd_rpc_config:json_encode(#{
                        <<"provider">> => Provider,
                        <<"image_url">> => ImageUrl,
                        <<"content_type">> => CT,
                        <<"worker">> => maps:get(<<"worker">>, Meta, <<"unknown">>),
                        <<"namespace">> => maps:get(<<"namespace">>, Meta, <<"default">>)
                    }),
                    Url = <<Endpoint/binary, "/info">>,
                    Headers = downstream_headers(Cfg, [
                        {"content-type", "application/json"},
                        {"accept", "application/json"}
                    ]),
                    case http_post(Url, Headers, "application/json", ReqBody, Cfg) of
                        {ok, Status, _RespHdrs, RespBody} when Status >= 200, Status < 300 ->
                            normalize_info_response(RespBody, CT, undefined, Provider);
                        {ok, Status, _RespHdrs, RespBody} ->
                            downstream_status_error(<<"info">>, Status, RespBody);
                        {error, Reason} ->
                            downstream_transport_error(<<"info">>, Endpoint, Reason)
                    end
            end
    end.

call_imaginary_info(Endpoint, ImgBytes, CT, Cfg) ->
    Url = <<Endpoint/binary, "/info">>,
    Headers = downstream_headers(Cfg, [{"accept", "application/json"}]),
    case http_post(Url, Headers, binary_to_list(CT), ImgBytes, Cfg) of
        {ok, Status, _RespHdrs, RespBody} when Status >= 200, Status < 300 ->
            normalize_info_response(RespBody, CT, byte_size(ImgBytes), <<"imaginary">>);
        {ok, Status, _RespHdrs, RespBody} ->
            downstream_status_error(<<"info">>, Status, RespBody);
        {error, Reason} ->
            downstream_transport_error(<<"info">>, Endpoint, Reason)
    end.

normalize_info_response(RespBody, FallbackCT, FallbackSize, Provider) ->
    case workerd_rpc_config:json_decode(RespBody) of
        {ok, RawMap} when is_map(RawMap) ->
            Data = unwrap_info_map(RawMap),
            RawFmt = pick_bin(Data, [<<"format">>, <<"type">>, <<"content_type">>, <<"mime">>], FallbackCT),
            Format = normalize_mime_format(RawFmt),
            Width = pick_int(Data, [<<"width">>], undefined),
            Height = pick_int(Data, [<<"height">>], undefined),
            FileSize = pick_int(Data, [<<"fileSize">>, <<"file_size">>, <<"size">>], FallbackSize),
            Base = #{
                <<"format">> => Format,
                <<"provider">> => Provider
            },
            WithSize = case FileSize of
                S when is_integer(S), Format =/= <<"image/svg+xml">> -> Base#{<<"fileSize">> => S};
                _ -> Base
            end,
            WithW = case Width of
                W when is_integer(W) -> WithSize#{<<"width">> => W};
                _ -> WithSize
            end,
            WithH = case Height of
                H when is_integer(H) -> WithW#{<<"height">> => H};
                _ -> WithW
            end,
            {ok, WithH};
        _ ->
            bump_counter(downstream_errors),
            {error, <<"downstream_invalid_response">>,
             <<"Downstream images service returned non-JSON response for info">>}
    end.

unwrap_info_map(#{<<"result">> := Res}) when is_map(Res) ->
    Res;
unwrap_info_map(#{<<"thumbor">> := #{<<"source">> := Src}} = Root) when is_map(Src) ->
    maps:merge(Root, Src);
unwrap_info_map(Map) ->
    Map.

%%%===================================================================
%%% Transform Operation
%%%===================================================================

do_transform(Payload, Meta, #{provider := Provider, endpoint := Endpoint} = Cfg) ->
    case extract_image_input(Payload) of
        {error, Code, Msg} ->
            {error, Code, Msg};
        {ok, Input} ->
            Transforms = normalize_transforms(maps:get(<<"transforms">>, Payload, maps:get(<<"transform">>, Payload, []))),
            Overlays = normalize_overlays(maps:get(<<"overlays">>, Payload, maps:get(<<"draws">>, Payload, []))),
            Output = normalize_output(maps:get(<<"output">>, Payload, #{})),
            case validate_overlays(Overlays) of
                {error, Code, Msg} ->
                    {error, Code, Msg};
                ok ->
                    dispatch_transform(Provider, Endpoint, Input, Transforms, Overlays, Output, Meta, Cfg)
            end
    end.

dispatch_transform(<<"imaginary">>, Endpoint, #{kind := bytes, bytes := ImgBytes, content_type := CT},
                   Transforms, Overlays, Output, _Meta, Cfg) ->
    {Path, QueryStr} = build_imaginary_request(Transforms, Overlays, Output),
    Url = case QueryStr of
        <<>> -> <<Endpoint/binary, Path/binary>>;
        _ -> <<Endpoint/binary, Path/binary, "?", QueryStr/binary>>
    end,
    Headers = downstream_headers(Cfg, []),
    case http_post(Url, Headers, binary_to_list(CT), ImgBytes, Cfg) of
        {ok, Status, RespHdrs, RespBody} when Status >= 200, Status < 300 ->
            normalize_transform_response(RespHdrs, RespBody, Output, <<"imaginary">>);
        {ok, Status, _RespHdrs, RespBody} ->
            downstream_status_error(<<"transform">>, Status, RespBody);
        {error, Reason} ->
            downstream_transport_error(<<"transform">>, Endpoint, Reason)
    end;

dispatch_transform(<<"imgproxy">>, Endpoint, #{kind := url, url := ImageUrl},
                   Transforms, [], Output, _Meta, Cfg) ->
    ImgproxyOpts = build_imgproxy_options(Transforms, Output),
    Path = case ImgproxyOpts of
        <<>> -> <<"/insecure/plain/", ImageUrl/binary>>;
        _ -> <<"/insecure/", ImgproxyOpts/binary, "/plain/", ImageUrl/binary>>
    end,
    Url = <<Endpoint/binary, Path/binary>>,
    Headers = downstream_headers(Cfg, []),
    case http_get(Url, Headers, Cfg) of
        {ok, Status, RespHdrs, RespBody} when Status >= 200, Status < 300 ->
            normalize_transform_response(RespHdrs, RespBody, Output, <<"imgproxy">>);
        {ok, Status, _RespHdrs, RespBody} ->
            downstream_status_error(<<"transform">>, Status, RespBody);
        {error, Reason} ->
            downstream_transport_error(<<"transform">>, Endpoint, Reason)
    end;

dispatch_transform(<<"thumbor">>, Endpoint, #{kind := url, url := ImageUrl},
                   Transforms, [], Output, _Meta, Cfg) ->
    ThumborPath = build_thumbor_path(Transforms, Output, ImageUrl),
    Url = <<Endpoint/binary, ThumborPath/binary>>,
    Headers = downstream_headers(Cfg, []),
    case http_get(Url, Headers, Cfg) of
        {ok, Status, RespHdrs, RespBody} when Status >= 200, Status < 300 ->
            normalize_transform_response(RespHdrs, RespBody, Output, <<"thumbor">>);
        {ok, Status, _RespHdrs, RespBody} ->
            downstream_status_error(<<"transform">>, Status, RespBody);
        {error, Reason} ->
            downstream_transport_error(<<"transform">>, Endpoint, Reason)
    end;

dispatch_transform(Provider, Endpoint, Input, Transforms, Overlays, Output, Meta, Cfg) ->
    ImgproxyOpts = build_imgproxy_options(Transforms, Output),
    BaseBody = #{
        <<"provider">> => Provider,
        <<"transforms">> => Transforms,
        <<"overlays">> => Overlays,
        <<"output">> => Output,
        <<"imgproxy_options">> => ImgproxyOpts,
        <<"worker">> => maps:get(<<"worker">>, Meta, <<"unknown">>),
        <<"namespace">> => maps:get(<<"namespace">>, Meta, <<"default">>)
    },
    FullBody = case Input of
        #{kind := bytes, base64 := ImgB64, content_type := CT} ->
            BaseBody#{<<"image_base64">> => ImgB64, <<"content_type">> => CT};
        #{kind := url, url := ImageUrl, content_type := CT} ->
            BaseBody#{<<"image_url">> => ImageUrl, <<"content_type">> => CT}
    end,
    ReqJson = workerd_rpc_config:json_encode(FullBody),
    Url = <<Endpoint/binary, "/transform">>,
    ExtraHeaders = [
        {"content-type", "application/json"},
        {"x-imgproxy-options", binary_to_list(ImgproxyOpts)}
    ],
    Headers = downstream_headers(Cfg, ExtraHeaders),
    case http_post(Url, Headers, "application/json", ReqJson, Cfg) of
        {ok, Status, RespHdrs, RespBody} when Status >= 200, Status < 300 ->
            normalize_transform_response(RespHdrs, RespBody, Output, Provider);
        {ok, Status, _RespHdrs, RespBody} ->
            downstream_status_error(<<"transform">>, Status, RespBody);
        {error, Reason} ->
            downstream_transport_error(<<"transform">>, Endpoint, Reason)
    end.

normalize_transform_response(RespHdrs, RespBody, Output, Provider) ->
    RespCT = header_value(RespHdrs, "content-type", <<>>),
    DefaultCT = maps:get(<<"format">>, Output, <<"application/octet-stream">>),
    case is_json_content_type(RespCT) of
        true ->
            case workerd_rpc_config:json_decode(RespBody) of
                {ok, RawMap} when is_map(RawMap) ->
                    Data = case maps:get(<<"result">>, RawMap, undefined) of
                        M when is_map(M) -> M;
                        _ -> RawMap
                    end,
                    ImgB64 = pick_bin(Data, [<<"image_base64">>, <<"image">>, <<"data">>], <<>>),
                    case ImgB64 of
                        <<>> ->
                            bump_counter(downstream_errors),
                            {error, <<"downstream_invalid_response">>,
                             <<"Downstream transform JSON response missing 'image_base64'">>};
                        _ ->
                            CT0 = pick_bin(Data, [<<"content_type">>, <<"contentType">>, <<"format">>], DefaultCT),
                            CT = normalize_mime_format(CT0),
                            Size = pick_int(Data, [<<"size">>, <<"fileSize">>], decoded_b64_size(ImgB64)),
                            Res0 = #{
                                <<"image_base64">> => ImgB64,
                                <<"content_type">> => CT,
                                <<"format">> => CT,
                                <<"size">> => Size,
                                <<"provider">> => Provider
                            },
                            Res1 = maybe_put_int(Res0, <<"width">>, pick_int(Data, [<<"width">>], undefined)),
                            Res2 = maybe_put_int(Res1, <<"height">>, pick_int(Data, [<<"height">>], undefined)),
                            {ok, Res2}
                    end;
                _ ->
                    bump_counter(downstream_errors),
                    {error, <<"downstream_invalid_response">>,
                     <<"Downstream transform returned invalid JSON response">>}
            end;
        false ->
            CT = case RespCT of
                <<>> -> detect_content_type(DefaultCT, RespBody);
                _ -> strip_ct_params(RespCT)
            end,
            {ok, #{
                <<"image_base64">> => base64:encode(RespBody),
                <<"content_type">> => CT,
                <<"format">> => CT,
                <<"size">> => byte_size(RespBody),
                <<"provider">> => Provider
            }}
    end.

%%%===================================================================
%%% Provider-Specific Request Builders
%%%===================================================================

build_imgproxy_options(Transforms, Output) ->
    Merged = lists:foldl(fun(T, Acc) -> maps:merge(Acc, T) end, #{}, Transforms),
    W = pick_int(Merged, [<<"width">>], 0),
    H = pick_int(Merged, [<<"height">>], 0),
    Fit = map_imgproxy_fit(pick_bin(Merged, [<<"fit">>], <<"contain">>)),
    Segs0 = [],
    Segs1 = case W > 0 orelse H > 0 of
        true ->
            [iolist_to_binary(io_lib:format("rs:~s:~B:~B", [Fit, W, H])) | Segs0];
        false ->
            Segs0
    end,
    Segs2 = case pick_int(Merged, [<<"rotate">>], undefined) of
        Rot when is_integer(Rot), Rot =/= 0 ->
            [iolist_to_binary(io_lib:format("rot:~B", [Rot])) | Segs1];
        _ ->
            Segs1
    end,
    Segs3 = case pick_num(Merged, [<<"blur">>], undefined) of
        Blur when is_number(Blur), Blur > 0 ->
            [iolist_to_binary(io_lib:format("bl:~s", [format_num(Blur)])) | Segs2];
        _ ->
            Segs2
    end,
    Segs4 = case pick_num(Merged, [<<"sharpen">>], undefined) of
        Sh when is_number(Sh), Sh > 0 ->
            [iolist_to_binary(io_lib:format("sh:~s", [format_num(Sh)])) | Segs3];
        _ ->
            Segs3
    end,
    Segs5 = case pick_num(Merged, [<<"dpr">>], undefined) of
        Dpr when is_number(Dpr), Dpr > 0 ->
            [iolist_to_binary(io_lib:format("dpr:~s", [format_num(Dpr)])) | Segs4];
        _ ->
            Segs4
    end,
    Segs6 = case pick_bin(Merged, [<<"gravity">>], <<>>) of
        <<>> -> Segs5;
        G -> [<<"g:", G/binary>> | Segs5]
    end,
    Segs7 = case pick_bin(Merged, [<<"background">>], pick_bin(Output, [<<"background">>], <<>>)) of
        <<>> -> Segs6;
        Bg -> [<<"bg:", (strip_hash(Bg))/binary>> | Segs6]
    end,
    Quality = pick_int(Output, [<<"quality">>], pick_int(Merged, [<<"quality">>], undefined)),
    Segs8 = case Quality of
        Q when is_integer(Q), Q > 0 ->
            [iolist_to_binary(io_lib:format("q:~B", [Q])) | Segs7];
        _ ->
            Segs7
    end,
    Segs9 = case pick_bin(Output, [<<"format">>], <<>>) of
        <<>> -> Segs8;
        Fmt ->
            case mime_to_ext(Fmt) of
                <<>> -> Segs8;
                Ext -> [<<"f:", Ext/binary>> | Segs8]
            end
    end,
    iolist_to_binary(lists:join(<<"/">>, lists:reverse(Segs9))).

map_imgproxy_fit(<<"cover">>) -> <<"fill">>;
map_imgproxy_fit(<<"crop">>) -> <<"fill">>;
map_imgproxy_fit(<<"squeeze">>) -> <<"force">>;
map_imgproxy_fit(<<"scale-down">>) -> <<"fit">>;
map_imgproxy_fit(<<"pad">>) -> <<"fit">>;
map_imgproxy_fit(_) -> <<"fit">>.

build_imaginary_request(Transforms, Overlays, Output) ->
    Merged = lists:foldl(fun(T, Acc) -> maps:merge(Acc, T) end, #{}, Transforms),
    Params0 = [],
    Params1 = case pick_int(Merged, [<<"width">>], undefined) of
        W when is_integer(W), W > 0 -> [{<<"width">>, integer_to_binary(W)} | Params0];
        _ -> Params0
    end,
    Params2 = case pick_int(Merged, [<<"height">>], undefined) of
        H when is_integer(H), H > 0 -> [{<<"height">>, integer_to_binary(H)} | Params1];
        _ -> Params1
    end,
    Params3 = case pick_int(Output, [<<"quality">>], pick_int(Merged, [<<"quality">>], undefined)) of
        Q when is_integer(Q), Q > 0 -> [{<<"quality">>, integer_to_binary(Q)} | Params2];
        _ -> Params2
    end,
    Params4 = case pick_bin(Output, [<<"format">>], <<>>) of
        <<>> -> Params3;
        Fmt ->
            case mime_to_ext(Fmt) of
                <<>> -> Params3;
                Ext -> [{<<"type">>, Ext} | Params3]
            end
    end,
    Params5 = case pick_int(Merged, [<<"rotate">>], undefined) of
        Rot when is_integer(Rot), Rot =/= 0 -> [{<<"rotate">>, integer_to_binary(Rot)} | Params4];
        _ -> Params4
    end,
    Params6 = case pick_num(Merged, [<<"blur">>], undefined) of
        B when is_number(B), B > 0 -> [{<<"sigma">>, format_num(B)} | Params5];
        _ -> Params5
    end,
    Params7 = case pick_bin(Merged, [<<"background">>], pick_bin(Output, [<<"background">>], <<>>)) of
        <<>> -> Params6;
        Bg -> [{<<"background">>, Bg} | Params6]
    end,
    Path = case {length(Transforms) > 1 orelse Overlays =/= [],
                 maps:is_key(<<"width">>, Merged) orelse maps:is_key(<<"height">>, Merged)} of
        {true, _} -> <<"/pipeline">>;
        {false, true} -> <<"/resize">>;
        {false, false} -> <<"/convert">>
    end,
    FinalParams = case Path of
        <<"/pipeline">> ->
            Ops = build_imaginary_pipeline_ops(Transforms, Overlays, Output),
            [{<<"operations">>, workerd_rpc_config:json_encode(Ops)}];
        _ ->
            lists:reverse(Params7)
    end,
    Query = encode_query_params(FinalParams),
    {Path, Query}.

build_imaginary_pipeline_ops(Transforms, Overlays, Output) ->
    TOps = lists:filtermap(
        fun(T) ->
            P = maps:with([<<"width">>, <<"height">>, <<"quality">>, <<"rotate">>, <<"background">>], T),
            case map_size(P) > 0 of
                true ->
                    OpName = case maps:is_key(<<"width">>, P) orelse maps:is_key(<<"height">>, P) of
                        true -> <<"resize">>;
                        false -> <<"rotate">>
                    end,
                    {true, #{<<"operation">> => OpName, <<"params">> => P}};
                false ->
                    false
            end
        end,
        Transforms
    ),
    OOps = [
        #{
            <<"operation">> => <<"watermarkimage">>,
            <<"params">> => maps:merge(
                #{<<"image_base64">> => maps:get(<<"image_base64">>, Ov, <<>>)},
                workerd_rpc_config:ensure_map(maps:get(<<"options">>, Ov, #{}))
            )
        }
        || Ov <- Overlays
    ],
    OutOps = case pick_bin(Output, [<<"format">>], <<>>) of
        <<>> -> [];
        Fmt ->
            OutP0 = #{<<"type">> => mime_to_ext(Fmt)},
            OutP = case pick_int(Output, [<<"quality">>], undefined) of
                Q when is_integer(Q), Q > 0 -> OutP0#{<<"quality">> => Q};
                _ -> OutP0
            end,
            [#{<<"operation">> => <<"convert">>, <<"params">> => OutP}]
    end,
    TOps ++ OOps ++ OutOps.

build_thumbor_path(Transforms, Output, ImageUrl) ->
    Merged = lists:foldl(fun(T, Acc) -> maps:merge(Acc, T) end, #{}, Transforms),
    W = pick_int(Merged, [<<"width">>], 0),
    H = pick_int(Merged, [<<"height">>], 0),
    SizeSeg = case W > 0 orelse H > 0 of
        true ->
            FitPrefix = case pick_bin(Merged, [<<"fit">>], <<"contain">>) of
                <<"contain">> -> <<"fit-in/">>;
                <<"scale-down">> -> <<"fit-in/">>;
                _ -> <<>>
            end,
            <<FitPrefix/binary, (integer_to_binary(W))/binary, "x", (integer_to_binary(H))/binary>>;
        false ->
            <<>>
    end,
    Filters0 = [],
    Filters1 = case pick_int(Output, [<<"quality">>], pick_int(Merged, [<<"quality">>], undefined)) of
        Q when is_integer(Q), Q > 0 -> [<<"quality(", (integer_to_binary(Q))/binary, ")">> | Filters0];
        _ -> Filters0
    end,
    Filters2 = case pick_bin(Output, [<<"format">>], <<>>) of
        <<>> -> Filters1;
        Fmt ->
            case mime_to_ext(Fmt) of
                <<>> -> Filters1;
                Ext -> [<<"format(", Ext/binary, ")">> | Filters1]
            end
    end,
    Filters3 = case pick_int(Merged, [<<"rotate">>], undefined) of
        Rot when is_integer(Rot), Rot =/= 0 -> [<<"rotate(", (integer_to_binary(Rot))/binary, ")">> | Filters2];
        _ -> Filters2
    end,
    Filters4 = case pick_num(Merged, [<<"blur">>], undefined) of
        B when is_number(B), B > 0 -> [<<"blur(", (format_num(B))/binary, ")">> | Filters3];
        _ -> Filters3
    end,
    FilterSeg = case Filters4 of
        [] -> <<>>;
        _ -> <<"filters:", (iolist_to_binary(lists:join(<<":">>, lists:reverse(Filters4))))/binary>>
    end,
    Parts = [P || P <- [<<"unsafe">>, SizeSeg, FilterSeg, uri_string:quote(ImageUrl)], P =/= <<>>],
    <<"/", (iolist_to_binary(lists:join(<<"/">>, Parts)))/binary>>.

%%%===================================================================
%%% Input Parsing & Normalization
%%%===================================================================

extract_image_input(Payload) ->
    RawB64 = pick_bin(Payload, [<<"image_base64">>, <<"image">>, <<"data">>], <<>>),
    RawUrl = pick_bin(Payload, [<<"image_url">>, <<"url">>], <<>>),
    DeclaredCT = pick_bin(Payload, [<<"content_type">>, <<"contentType">>], <<>>),
    case {RawB64, RawUrl} of
        {<<>>, <<>>} ->
            {error, <<"invalid_input">>,
             <<"Images operation requires 'image_base64' (base64-encoded image bytes) or 'image_url'">>};
        {B64, _} when B64 =/= <<>> ->
            case safe_base64_decode(B64) of
                {ok, Bytes} ->
                    CT = detect_content_type(DeclaredCT, Bytes),
                    {ok, #{kind => bytes, bytes => Bytes, base64 => B64, content_type => CT}};
                error ->
                    {error, <<"invalid_input">>, <<"Invalid base64 encoding in 'image_base64'">>}
            end;
        {<<>>, Url} ->
            CT = case DeclaredCT of
                <<>> -> <<"application/octet-stream">>;
                _ -> DeclaredCT
            end,
            {ok, #{kind => url, url => Url, content_type => CT}}
    end.

normalize_transforms(List) when is_list(List) ->
    [workerd_rpc_config:ensure_map(T) || T <- List, is_map(T)];
normalize_transforms(Map) when is_map(Map) ->
    [Map];
normalize_transforms(_) ->
    [].

normalize_overlays(List) when is_list(List) ->
    [workerd_rpc_config:ensure_map(O) || O <- List, is_map(O)];
normalize_overlays(_) ->
    [].

validate_overlays([]) ->
    ok;
validate_overlays([Ov | Rest]) ->
    B64 = pick_bin(Ov, [<<"image_base64">>, <<"image">>, <<"data">>], <<>>),
    Url = pick_bin(Ov, [<<"image_url">>, <<"url">>], <<>>),
    case {B64, Url} of
        {<<>>, <<>>} ->
            {error, <<"invalid_input">>, <<"Each draw overlay requires 'image_base64' or 'image_url'">>};
        {B, _} when B =/= <<>> ->
            case safe_base64_decode(B) of
                {ok, _} -> validate_overlays(Rest);
                error -> {error, <<"invalid_input">>, <<"Invalid base64 encoding in overlay 'image_base64'">>}
            end;
        _ ->
            validate_overlays(Rest)
    end.

normalize_output(Out) when is_map(Out) ->
    case pick_bin(Out, [<<"format">>], <<>>) of
        <<>> -> Out;
        Fmt -> Out#{<<"format">> => normalize_mime_format(Fmt)}
    end;
normalize_output(_) ->
    #{}.

parse_http_transform_opts(Headers, Meta) ->
    FromHdr = case maps:get(<<"x-images-options">>, Headers, <<>>) of
        <<>> -> #{};
        Raw ->
            case workerd_rpc_config:json_decode(Raw) of
                {ok, M} when is_map(M) -> M;
                _ -> #{}
            end
    end,
    Query = workerd_rpc_config:ensure_map(maps:get(<<"query">>, Meta, #{})),
    case map_size(FromHdr) > 0 of
        true ->
            FromHdr;
        false ->
            T0 = #{},
            T1 = maybe_put_int(T0, <<"width">>, pick_int(Query, [<<"width">>], undefined)),
            T2 = maybe_put_int(T1, <<"height">>, pick_int(Query, [<<"height">>], undefined)),
            T3 = maybe_put_bin(T2, <<"fit">>, pick_bin(Query, [<<"fit">>], <<>>)),
            T4 = maybe_put_int(T3, <<"rotate">>, pick_int(Query, [<<"rotate">>], undefined)),
            Out0 = #{},
            Out1 = maybe_put_bin(Out0, <<"format">>, pick_bin(Query, [<<"format">>], <<>>)),
            Out2 = maybe_put_int(Out1, <<"quality">>, pick_int(Query, [<<"quality">>], undefined)),
            #{
                <<"transforms">> => case map_size(T4) > 0 of true -> [T4]; false -> [] end,
                <<"overlays">> => [],
                <<"output">> => Out2
            }
    end.

%%%===================================================================
%%% Outbound HTTP Client (httpc + TLS)
%%%===================================================================

ensure_http_started() ->
    _ = application:ensure_all_started(inets),
    _ = application:ensure_all_started(ssl),
    ok.

downstream_headers(#{provider := Provider, api_key := ApiKey}, Extra) ->
    Base = [
        {"x-workerd-binding", "images"},
        {"x-images-provider", binary_to_list(Provider)}
    ],
    Auth = case ApiKey of
        <<>> ->
            [];
        Key ->
            KeyStr = binary_to_list(Key),
            case Provider of
                <<"imaginary">> ->
                    [{"authorization", "Bearer " ++ KeyStr}, {"api-key", KeyStr}, {"x-api-key", KeyStr}];
                _ ->
                    [{"authorization", "Bearer " ++ KeyStr}, {"x-api-key", KeyStr}]
            end
    end,
    Base ++ Auth ++ Extra.

http_options(Url, #{timeout_ms := TimeoutMs, insecure_tls := InsecureTls}) ->
    Base = [
        {timeout, TimeoutMs},
        {connect_timeout, min(TimeoutMs, 5000)}
    ],
    case Url of
        <<"https://", _/binary>> ->
            SslOpts = case InsecureTls of
                true ->
                    [{verify, verify_none}];
                false ->
                    try public_key:cacerts_get() of
                        CaCerts when is_list(CaCerts) ->
                            [{verify, verify_peer}, {cacerts, CaCerts}];
                        _ ->
                            [{verify, verify_peer}]
                    catch
                        _:_ -> [{verify, verify_peer}]
                    end
            end,
            [{ssl, SslOpts} | Base];
        _ ->
            Base
    end.

http_get(Url, Headers, Cfg) ->
    ensure_http_started(),
    Req = {binary_to_list(Url), Headers},
    case httpc:request(get, Req, http_options(Url, Cfg), [{body_format, binary}]) of
        {ok, {{_Vsn, Status, _Reason}, RespHdrs, RespBody}} ->
            {ok, Status, RespHdrs, RespBody};
        {error, Reason} ->
            {error, Reason}
    end.

http_post(Url, Headers, ContentType, Body, Cfg) ->
    ensure_http_started(),
    Req = {binary_to_list(Url), Headers, ContentType, Body},
    case httpc:request(post, Req, http_options(Url, Cfg), [{body_format, binary}]) of
        {ok, {{_Vsn, Status, _Reason}, RespHdrs, RespBody}} ->
            {ok, Status, RespHdrs, RespBody};
        {error, Reason} ->
            {error, Reason}
    end.

downstream_status_error(Op, Status, RespBody) ->
    bump_counter(downstream_errors),
    Snippet = truncate_bin(RespBody, 512),
    Msg = iolist_to_binary(io_lib:format(
        "Downstream images service rejected ~s with HTTP ~B: ~s",
        [Op, Status, Snippet]
    )),
    {error, <<"downstream_error">>, Msg}.

downstream_transport_error(Op, Endpoint, Reason) ->
    bump_counter(downstream_errors),
    Msg = iolist_to_binary(io_lib:format(
        "Failed to reach downstream images service (~s) for ~s: ~p",
        [Endpoint, Op, Reason]
    )),
    {error, <<"downstream_unreachable">>, Msg}.

%%%===================================================================
%%% HTTP Reply Helpers
%%%===================================================================

json_http_reply(Status, Map) ->
    {reply, Status, [{<<"Content-Type">>, <<"application/json">>}],
     workerd_rpc_config:json_encode(Map)}.

error_http_reply(Code, Msg) ->
    Status = case Code of
        <<"downstream_not_configured">> -> 412;
        <<"binding_disabled">> -> 403;
        <<"invalid_input">> -> 400;
        <<"method_not_allowed">> -> 405;
        <<"downstream_unreachable">> -> 502;
        <<"downstream_error">> -> 502;
        <<"downstream_invalid_response">> -> 502;
        _ -> 400
    end,
    json_http_reply(Status, #{
        <<"ok">> => false,
        <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}
    }).

%%%===================================================================
%%% Format / Magic-Byte / Utility Helpers
%%%===================================================================

detect_content_type(Declared, Bytes) ->
    Cleaned = strip_ct_params(string:trim(workerd_rpc_config:to_binary(Declared))),
    case Cleaned of
        <<"image/", _/binary>> -> Cleaned;
        _ -> detect_magic_mime(Bytes)
    end.

detect_magic_mime(<<16#89, "PNG", 13, 10, 26, 10, _/binary>>) -> <<"image/png">>;
detect_magic_mime(<<16#FF, 16#D8, 16#FF, _/binary>>) -> <<"image/jpeg">>;
detect_magic_mime(<<"GIF87a", _/binary>>) -> <<"image/gif">>;
detect_magic_mime(<<"GIF89a", _/binary>>) -> <<"image/gif">>;
detect_magic_mime(<<"RIFF", _:32, "WEBP", _/binary>>) -> <<"image/webp">>;
detect_magic_mime(<<_:32, "ftypavif", _/binary>>) -> <<"image/avif">>;
detect_magic_mime(<<_:32, "ftypavis", _/binary>>) -> <<"image/avif">>;
detect_magic_mime(Bin) when is_binary(Bin) ->
    Trimmed = string:trim(Bin, leading),
    case Trimmed of
        <<"<svg", _/binary>> -> <<"image/svg+xml">>;
        <<"<?xml", _/binary>> ->
            case binary:match(Trimmed, <<"<svg">>) of
                nomatch -> <<"application/octet-stream">>;
                _ -> <<"image/svg+xml">>
            end;
        _ ->
            <<"application/octet-stream">>
    end;
detect_magic_mime(_) ->
    <<"application/octet-stream">>.

normalize_mime_format(Raw) ->
    Low = string:lowercase(strip_ct_params(string:trim(workerd_rpc_config:to_binary(Raw)))),
    case Low of
        <<"png">> -> <<"image/png">>;
        <<"jpg">> -> <<"image/jpeg">>;
        <<"jpeg">> -> <<"image/jpeg">>;
        <<"webp">> -> <<"image/webp">>;
        <<"avif">> -> <<"image/avif">>;
        <<"gif">> -> <<"image/gif">>;
        <<"svg">> -> <<"image/svg+xml">>;
        <<"svg+xml">> -> <<"image/svg+xml">>;
        <<"image/jpg">> -> <<"image/jpeg">>;
        <<>> -> <<"application/octet-stream">>;
        Other -> Other
    end.

mime_to_ext(Raw) ->
    case normalize_mime_format(Raw) of
        <<"image/png">> -> <<"png">>;
        <<"image/jpeg">> -> <<"jpeg">>;
        <<"image/webp">> -> <<"webp">>;
        <<"image/avif">> -> <<"avif">>;
        <<"image/gif">> -> <<"gif">>;
        <<"image/svg+xml">> -> <<"svg">>;
        <<"rgb">> -> <<"rgb">>;
        <<"rgba">> -> <<"rgba">>;
        _ -> <<>>
    end.

strip_ct_params(Bin) ->
    case binary:split(Bin, <<";">>) of
        [Head | _] -> string:trim(Head);
        _ -> Bin
    end.

is_json_content_type(CT) ->
    binary:match(string:lowercase(CT), <<"json">>) =/= nomatch.

header_value([], _NameLower, Default) ->
    Default;
header_value([{K, V} | Rest], NameLower, Default) ->
    case string:lowercase(K) =:= NameLower of
        true -> workerd_rpc_config:to_binary(V);
        false -> header_value(Rest, NameLower, Default)
    end.

encode_query_params(Pairs) ->
    Parts = [
        <<(uri_string:quote(K))/binary, "=", (uri_string:quote(V))/binary>>
        || {K, V} <- Pairs
    ],
    iolist_to_binary(lists:join(<<"&">>, Parts)).

safe_base64_decode(Bin) ->
    try
        {ok, base64:decode(Bin)}
    catch
        _:_ -> error
    end.

decoded_b64_size(Bin) ->
    case safe_base64_decode(Bin) of
        {ok, Raw} -> byte_size(Raw);
        error -> 0
    end.

strip_hash(<<"#", Rest/binary>>) -> Rest;
strip_hash(Other) -> Other.

format_num(N) when is_integer(N) -> integer_to_binary(N);
format_num(N) when is_float(N) -> float_to_binary(N, [short]).

truncate_bin(Bin, Max) when byte_size(Bin) =< Max -> Bin;
truncate_bin(Bin, Max) -> <<(binary:part(Bin, 0, Max))/binary, "...">>.

first_non_empty_env([]) ->
    undefined;
first_non_empty_env([Key | Rest]) ->
    case os:getenv(Key) of
        false -> first_non_empty_env(Rest);
        "" -> first_non_empty_env(Rest);
        Val ->
            case string:trim(Val) of
                "" -> first_non_empty_env(Rest);
                Trimmed -> Trimmed
            end
    end.

pick_bin(Map, Keys, Default) ->
    case pick_val(Map, Keys, undefined) of
        undefined -> Default;
        null -> Default;
        <<>> -> Default;
        "" -> Default;
        V -> workerd_rpc_config:to_binary(V)
    end.

pick_int(Map, Keys, Default) ->
    case pick_val(Map, Keys, undefined) of
        undefined -> Default;
        null -> Default;
        V when is_integer(V) -> V;
        V when is_float(V) -> round(V);
        V -> workerd_rpc_config:to_integer(V, Default)
    end.

pick_num(Map, Keys, Default) ->
    case pick_val(Map, Keys, undefined) of
        undefined -> Default;
        null -> Default;
        V when is_number(V) -> V;
        V -> workerd_rpc_config:to_integer(V, Default)
    end.

pick_val(_Map, [], Default) ->
    Default;
pick_val(Map, [K | Rest], Default) ->
    case maps:find(K, Map) of
        {ok, V} when V =/= undefined, V =/= null -> V;
        _ -> pick_val(Map, Rest, Default)
    end.

maybe_put_int(Map, _Key, undefined) -> Map;
maybe_put_int(Map, Key, Val) when is_integer(Val) -> Map#{Key => Val};
maybe_put_int(Map, _Key, _) -> Map.

maybe_put_bin(Map, _Key, <<>>) -> Map;
maybe_put_bin(Map, Key, Val) when is_binary(Val) -> Map#{Key => Val};
maybe_put_bin(Map, _Key, _) -> Map.

%%%===================================================================
%%% Stats ETS Helpers
%%%===================================================================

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

bump_counter(Key) ->
    ensure_stats_table(),
    _ = ets:update_counter(?STATS_TAB, Key, {2, 1}, {Key, 0}),
    ok.

get_counter(Key) ->
    case ets:whereis(?STATS_TAB) of
        undefined ->
            0;
        _ ->
            case ets:lookup(?STATS_TAB, Key) of
                [{_, N}] -> N;
                [] -> 0
            end
    end.
