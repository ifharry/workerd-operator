-module(workerd_binding_images_tests).
-include_lib("eunit/include/eunit.hrl").

%% Sample minimal valid PNG header bytes for testing magic-byte Content-Type detection
-define(SAMPLE_PNG, <<16#89, "PNG", 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 0, 0, 0, 1, 0, 0, 0, 1>>).
-define(SAMPLE_WEBP, <<"RIFF", 12:32/little, "WEBP", "VP8 ", 0, 0, 0, 0>>).

images_binding_test_() ->
    {setup,
     fun() ->
         clear_images_env(),
         _ = application:load(workerd_rpc),
         application:set_env(workerd_rpc, tcp_port, 0),
         application:set_env(workerd_rpc, http_port, 0),
         application:set_env(workerd_rpc, auth_token, <<>>),
         application:set_env(workerd_rpc, federation_peers, []),
         {ok, _} = application:ensure_all_started(workerd_rpc),
         #{
             tcp_port => workerd_rpc_tcp:port(),
             http_port => workerd_rpc_http:port()
         }
     end,
     fun(_Ctx) ->
         clear_images_env(),
         application:stop(workerd_rpc)
     end,
     fun(Ctx) ->
         [
             {"Auto-discovery, catalog metadata & 412 downstream_not_configured",
              fun() -> test_autodiscovery_and_unconfigured(Ctx) end},
             {"Feature toggle BINDING_IMAGES_ENABLED=false returns HTTP 403",
              fun() -> test_feature_toggle_disabled(Ctx) end},
             {"Real HTTP downstream (imgproxy/JSON & binary + overlays + raw HTTP)",
              fun() -> test_imgproxy_and_sharp_downstream(Ctx) end},
             {"Real HTTP downstream (imaginary binary /info, /resize & /pipeline)",
              fun() -> test_imaginary_downstream(Ctx) end},
             {"Real HTTP downstream (thumbor URL /unsafe/meta & transform)",
              fun() -> test_thumbor_downstream(Ctx) end},
             {"BINDINGS_CONFIG_JSON fallback & input/error handling",
              fun() -> test_config_json_and_errors(Ctx) end}
         ]
     end}.

%%%===================================================================
%%% 1. Auto-Discovery & Unconfigured 412 Guard
%%%===================================================================

test_autodiscovery_and_unconfigured(#{http_port := Port}) ->
    clear_images_env(),
    try
        {ok, Entry} = workerd_native_bindings:get_binding(<<"images">>),
        ?assertEqual(<<"images">>, maps:get(<<"key">>, Entry)),
        ?assertEqual(<<"Images">>, maps:get(<<"name">>, Entry)),
        ?assertEqual(<<"Media">>, maps:get(<<"category">>, Entry)),
        ?assertEqual(true, maps:get(<<"implemented">>, Entry)),
        ?assertEqual(true, maps:get(<<"requires_downstream">>, Entry)),
        ?assertEqual(false, maps:get(<<"downstream_configured">>, Entry)),
        ?assertEqual(<<"imgproxy">>, maps:get(<<"downstream_provider">>, Entry)),
        ?assertNotEqual(<<>>, maps:get(<<"downstream_hint">>, Entry)),

        %% Direct invoke returns downstream_not_configured
        ?assertMatch(
            {error, <<"downstream_not_configured">>, _},
            workerd_native_bindings:invoke(<<"images">>, <<"info">>, #{
                <<"image_base64">> => base64:encode(?SAMPLE_PNG)
            }, #{})
        ),

        %% HTTP POST /rpc/v1/native/images/info -> HTTP 412
        {412, InfoResp} = http_json(post, Port, "/rpc/v1/native/images/info", #{
            <<"image_base64">> => base64:encode(?SAMPLE_PNG)
        }),
        ?assertEqual(false, maps:get(<<"ok">>, InfoResp)),
        ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, InfoResp))),

        %% HTTP POST /rpc/v1/native/images/transform -> HTTP 412
        {412, TxResp} = http_json(post, Port, "/rpc/v1/native/images/transform", #{
            <<"image_base64">> => base64:encode(?SAMPLE_PNG),
            <<"transforms">> => [#{<<"width">> => 200}],
            <<"output">> => #{<<"format">> => <<"image/webp">>}
        }),
        ?assertEqual(false, maps:get(<<"ok">>, TxResp)),
        ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, TxResp))),

        %% Raw binary HTTP upload -> HTTP 412
        {412, _, RawErrBin} = http_req(post, Port, "/rpc/v1/native/images/transform",
            [{"content-type", "image/png"}], ?SAMPLE_PNG),
        {ok, RawErr} = workerd_rpc_config:json_decode(RawErrBin),
        ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, RawErr)))
    after
        clear_images_env()
    end.

%%%===================================================================
%%% 2. Feature Toggle Disabled -> HTTP 403
%%%===================================================================

test_feature_toggle_disabled(#{http_port := Port}) ->
    clear_images_env(),
    try
        true = os:putenv("BINDING_IMAGES_ENABLED", "false"),
        {403, Resp} = http_json(post, Port, "/rpc/v1/native/images/info", #{
            <<"image_base64">> => base64:encode(?SAMPLE_PNG)
        }),
        ?assertEqual(false, maps:get(<<"ok">>, Resp)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, Resp)))
    after
        clear_images_env()
    end.

%%%===================================================================
%%% 3. imgproxy & sharp JSON/Binary Downstream
%%%===================================================================

test_imgproxy_and_sharp_downstream(#{http_port := Port}) ->
    clear_images_env(),
    Self = self(),
    Handler = fun(Method, Path, Headers, Body) ->
        Self ! {mock_req, Method, Path, Headers, Body},
        case {Method, Path} of
            {<<"POST">>, <<"/info">>} ->
                RespJson = workerd_rpc_config:json_encode(#{
                    <<"format">> => <<"png">>,
                    <<"width">> => 1280,
                    <<"height">> => 720,
                    <<"fileSize">> => 42000
                }),
                {200, [{"Content-Type", "application/json"}], RespJson};
            {<<"POST">>, <<"/transform">>} ->
                {ok, Dec} = workerd_rpc_config:json_decode(Body),
                case maps:get(<<"provider">>, Dec, <<>>) of
                    <<"sharp">> ->
                        %% Return JSON envelope (sharp HTTP microservice style)
                        RespJson = workerd_rpc_config:json_encode(#{
                            <<"image_base64">> => base64:encode(?SAMPLE_WEBP),
                            <<"content_type">> => <<"image/webp">>,
                            <<"width">> => 300,
                            <<"height">> => 200
                        }),
                        {200, [{"Content-Type", "application/json"}], RespJson};
                    _ ->
                        %% Return raw transformed binary image
                        {200, [{"Content-Type", "image/webp"}], ?SAMPLE_WEBP}
                end;
            _ ->
                {404, [{"Content-Type", "text/plain"}], <<"not found">>}
        end
    end,
    {MockPid, MockPort} = start_mock_http(Handler),
    try
        Endpoint = lists:flatten(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        true = os:putenv("BINDING_IMAGES_ENDPOINT", Endpoint),
        true = os:putenv("BINDING_IMAGES_PROVIDER", "imgproxy"),
        true = os:putenv("BINDING_IMAGES_API_KEY", "img-secret-key"),

        %% Catalog dynamically reports downstream_configured => true
        {ok, Entry} = workerd_native_bindings:get_binding(<<"images">>),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, Entry)),
        ?assertEqual(<<"imgproxy">>, maps:get(<<"downstream_provider">>, Entry)),

        %% 1. info over HTTP RPC
        {200, InfoEnv} = http_json(post, Port, "/rpc/v1/native/images/info", #{
            <<"image_base64">> => base64:encode(?SAMPLE_PNG)
        }),
        ?assertEqual(true, maps:get(<<"ok">>, InfoEnv)),
        InfoRes = maps:get(<<"result">>, InfoEnv),
        ?assertEqual(<<"image/png">>, maps:get(<<"format">>, InfoRes)),
        ?assertEqual(1280, maps:get(<<"width">>, InfoRes)),
        ?assertEqual(720, maps:get(<<"height">>, InfoRes)),
        ?assertEqual(42000, maps:get(<<"fileSize">>, InfoRes)),

        receive
            {mock_req, <<"POST">>, <<"/info">>, InfoHdrs, InfoBody} ->
                ?assertEqual(<<"Bearer img-secret-key">>, maps:get(<<"authorization">>, InfoHdrs)),
                ?assertEqual(<<"img-secret-key">>, maps:get(<<"x-api-key">>, InfoHdrs)),
                ?assertEqual(<<"imgproxy">>, maps:get(<<"x-images-provider">>, InfoHdrs)),
                {ok, SentInfo} = workerd_rpc_config:json_decode(InfoBody),
                ?assertEqual(<<"image/png">>, maps:get(<<"content_type">>, SentInfo)),
                ?assertEqual(base64:encode(?SAMPLE_PNG), maps:get(<<"image_base64">>, SentInfo))
        after 2000 ->
            error(missing_mock_info_request)
        end,

        %% 2. transform with chained transforms + draw overlay + output format/quality
        {200, TxEnv} = http_json(post, Port, "/rpc/v1/native/images/transform", #{
            <<"image_base64">> => base64:encode(?SAMPLE_PNG),
            <<"transforms">> => [
                #{<<"width">> => 300, <<"height">> => 200, <<"fit">> => <<"cover">>},
                #{<<"rotate">> => 90, <<"blur">> => 2}
            ],
            <<"overlays">> => [
                #{
                    <<"image_base64">> => base64:encode(?SAMPLE_PNG),
                    <<"options">> => #{<<"opacity">> => 0.5, <<"bottom">> => 10, <<"right">> => 10}
                }
            ],
            <<"output">> => #{<<"format">> => <<"image/webp">>, <<"quality">> => 85}
        }),
        ?assertEqual(true, maps:get(<<"ok">>, TxEnv)),
        TxRes = maps:get(<<"result">>, TxEnv),
        ?assertEqual(<<"image/webp">>, maps:get(<<"content_type">>, TxRes)),
        ?assertEqual(base64:encode(?SAMPLE_WEBP), maps:get(<<"image_base64">>, TxRes)),
        ?assertEqual(byte_size(?SAMPLE_WEBP), maps:get(<<"size">>, TxRes)),

        receive
            {mock_req, <<"POST">>, <<"/transform">>, TxHdrs, TxBody} ->
                ?assertEqual(<<"rs:fill:300:200/rot:90/bl:2/q:85/f:webp">>,
                    maps:get(<<"x-imgproxy-options">>, TxHdrs)),
                {ok, SentTx} = workerd_rpc_config:json_decode(TxBody),
                ?assertEqual(2, length(maps:get(<<"transforms">>, SentTx))),
                ?assertEqual(1, length(maps:get(<<"overlays">>, SentTx))),
                ?assertEqual(<<"image/webp">>, maps:get(<<"format">>, maps:get(<<"output">>, SentTx)))
        after 2000 ->
            error(missing_mock_transform_request)
        end,

        %% 3. Raw binary HTTP upload -> returns raw transformed WebP binary
        OptsHdr = binary_to_list(workerd_rpc_config:json_encode(#{
            <<"transforms">> => [#{<<"width">> => 150}],
            <<"output">> => #{<<"format">> => <<"image/webp">>}
        })),
        {200, RawRespHdrs, RawRespBody} = http_req(post, Port, "/rpc/v1/native/images/transform", [
            {"content-type", "image/png"},
            {"x-images-options", OptsHdr}
        ], ?SAMPLE_PNG),
        ?assertEqual("image/webp", proplists:get_value("content-type", RawRespHdrs)),
        ?assertEqual(?SAMPLE_WEBP, RawRespBody),
        receive {mock_req, <<"POST">>, <<"/transform">>, _, _} -> ok after 2000 -> error(missing_raw_req) end,

        %% 4. Sharp JSON-response mode
        true = os:putenv("BINDING_IMAGES_PROVIDER", "sharp"),
        {200, SharpEnv} = http_json(post, Port, "/rpc/v1/native/images/transform", #{
            <<"image_base64">> => base64:encode(?SAMPLE_PNG),
            <<"transforms">> => [#{<<"width">> => 300, <<"height">> => 200}],
            <<"output">> => #{<<"format">> => <<"image/webp">>}
        }),
        SharpRes = maps:get(<<"result">>, SharpEnv),
        ?assertEqual(<<"image/webp">>, maps:get(<<"content_type">>, SharpRes)),
        ?assertEqual(300, maps:get(<<"width">>, SharpRes)),
        ?assertEqual(200, maps:get(<<"height">>, SharpRes)),
        receive {mock_req, <<"POST">>, <<"/transform">>, _, _} -> ok after 2000 -> error(missing_sharp_req) end
    after
        MockPid ! stop,
        clear_images_env()
    end.

%%%===================================================================
%%% 4. Imaginary Downstream (/info, /resize & /pipeline)
%%%===================================================================

test_imaginary_downstream(#{http_port := Port}) ->
    clear_images_env(),
    Self = self(),
    Handler = fun(Method, Path, Headers, Body) ->
        Self ! {imag_req, Method, Path, Headers, Body},
        case Path of
            <<"/info">> ->
                RespJson = workerd_rpc_config:json_encode(#{
                    <<"width">> => 640,
                    <<"height">> => 480,
                    <<"type">> => <<"png">>
                }),
                {200, [{"Content-Type", "application/json"}], RespJson};
            <<"/resize", _/binary>> ->
                {200, [{"Content-Type", "image/webp"}], ?SAMPLE_WEBP};
            <<"/pipeline", _/binary>> ->
                {200, [{"Content-Type", "image/webp"}], ?SAMPLE_WEBP};
            _ ->
                {404, [{"Content-Type", "text/plain"}], <<"unknown">>}
        end
    end,
    {MockPid, MockPort} = start_mock_http(Handler),
    try
        Endpoint = lists:flatten(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        true = os:putenv("BINDING_IMAGES_ENDPOINT", Endpoint),
        true = os:putenv("BINDING_IMAGES_PROVIDER", "imaginary"),
        true = os:putenv("BINDING_IMAGES_API_KEY", "imag-key"),

        %% Imaginary info sends raw binary PNG
        {200, InfoEnv} = http_json(post, Port, "/rpc/v1/native/images/info", #{
            <<"image_base64">> => base64:encode(?SAMPLE_PNG)
        }),
        InfoRes = maps:get(<<"result">>, InfoEnv),
        ?assertEqual(<<"image/png">>, maps:get(<<"format">>, InfoRes)),
        ?assertEqual(640, maps:get(<<"width">>, InfoRes)),
        ?assertEqual(480, maps:get(<<"height">>, InfoRes)),
        ?assertEqual(byte_size(?SAMPLE_PNG), maps:get(<<"fileSize">>, InfoRes)),

        receive
            {imag_req, <<"POST">>, <<"/info">>, Hdrs, RawBody} ->
                ?assertEqual(?SAMPLE_PNG, RawBody),
                ?assertEqual(<<"imag-key">>, maps:get(<<"api-key">>, Hdrs)),
                ?assertEqual(<<"image/png">>, maps:get(<<"content-type">>, Hdrs))
        after 2000 ->
            error(missing_imaginary_info_req)
        end,

        %% Single resize -> POST /resize?width=120&height=80&quality=80&type=webp
        {200, ResizeEnv} = http_json(post, Port, "/rpc/v1/native/images/transform", #{
            <<"image_base64">> => base64:encode(?SAMPLE_PNG),
            <<"transforms">> => [#{<<"width">> => 120, <<"height">> => 80}],
            <<"output">> => #{<<"format">> => <<"image/webp">>, <<"quality">> => 80}
        }),
        ?assertEqual(<<"image/webp">>, maps:get(<<"content_type">>, maps:get(<<"result">>, ResizeEnv))),
        receive
            {imag_req, <<"POST">>, ResizePath, _, RawResizeBody} ->
                ?assertEqual(?SAMPLE_PNG, RawResizeBody),
                ?assertNotEqual(nomatch, binary:match(ResizePath, <<"/resize?">>)),
                ?assertNotEqual(nomatch, binary:match(ResizePath, <<"width=120">>)),
                ?assertNotEqual(nomatch, binary:match(ResizePath, <<"type=webp">>))
        after 2000 ->
            error(missing_imaginary_resize_req)
        end,

        %% Transform + overlay -> POST /pipeline?operations=...
        {200, PipeEnv} = http_json(post, Port, "/rpc/v1/native/images/transform", #{
            <<"image_base64">> => base64:encode(?SAMPLE_PNG),
            <<"transforms">> => [#{<<"width">> => 200}],
            <<"overlays">> => [#{<<"image_base64">> => base64:encode(?SAMPLE_PNG), <<"options">> => #{<<"opacity">> => 0.7}}],
            <<"output">> => #{<<"format">> => <<"image/webp">>}
        }),
        ?assertEqual(<<"image/webp">>, maps:get(<<"content_type">>, maps:get(<<"result">>, PipeEnv))),
        receive
            {imag_req, <<"POST">>, PipePath, _, _} ->
                ?assertNotEqual(nomatch, binary:match(PipePath, <<"/pipeline?operations=">>))
        after 2000 ->
            error(missing_imaginary_pipeline_req)
        end
    after
        MockPid ! stop,
        clear_images_env()
    end.

%%%===================================================================
%%% 5. Thumbor URL Downstream (/unsafe/meta & /unsafe/fit-in/...)
%%%===================================================================

test_thumbor_downstream(#{http_port := Port}) ->
    clear_images_env(),
    Self = self(),
    Handler = fun(Method, Path, _Headers, _Body) ->
        Self ! {thumbor_req, Method, Path},
        case binary:match(Path, <<"/unsafe/meta/">>) of
            {0, _} ->
                RespJson = workerd_rpc_config:json_encode(#{
                    <<"thumbor">> => #{
                        <<"source">> => #{<<"width">> => 1024, <<"height">> => 768}
                    },
                    <<"format">> => <<"image/jpeg">>
                }),
                {200, [{"Content-Type", "application/json"}], RespJson};
            _ ->
                {200, [{"Content-Type", "image/webp"}], ?SAMPLE_WEBP}
        end
    end,
    {MockPid, MockPort} = start_mock_http(Handler),
    try
        Endpoint = lists:flatten(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        true = os:putenv("BINDING_IMAGES_ENDPOINT", Endpoint),
        true = os:putenv("BINDING_IMAGES_PROVIDER", "thumbor"),

        {200, InfoEnv} = http_json(post, Port, "/rpc/v1/native/images/info", #{
            <<"image_url">> => <<"https://example.com/photo.jpg">>
        }),
        InfoRes = maps:get(<<"result">>, InfoEnv),
        ?assertEqual(1024, maps:get(<<"width">>, InfoRes)),
        ?assertEqual(768, maps:get(<<"height">>, InfoRes)),
        ?assertEqual(<<"image/jpeg">>, maps:get(<<"format">>, InfoRes)),
        receive
            {thumbor_req, <<"GET">>, MetaPath} ->
                ?assertNotEqual(nomatch, binary:match(MetaPath, <<"/unsafe/meta/">>))
        after 2000 ->
            error(missing_thumbor_meta_req)
        end,

        {200, TxEnv} = http_json(post, Port, "/rpc/v1/native/images/transform", #{
            <<"image_url">> => <<"https://example.com/photo.jpg">>,
            <<"transforms">> => [#{<<"width">> => 320, <<"height">> => 240, <<"fit">> => <<"contain">>}],
            <<"output">> => #{<<"format">> => <<"image/webp">>, <<"quality">> => 75}
        }),
        ?assertEqual(<<"image/webp">>, maps:get(<<"content_type">>, maps:get(<<"result">>, TxEnv))),
        receive
            {thumbor_req, <<"GET">>, TxPath} ->
                ?assertNotEqual(nomatch, binary:match(TxPath, <<"/unsafe/fit-in/320x240/filters:quality(75):format(webp)/">>))
        after 2000 ->
            error(missing_thumbor_tx_req)
        end
    after
        MockPid ! stop,
        clear_images_env()
    end.

%%%===================================================================
%%% 6. BINDINGS_CONFIG_JSON Fallback & Error Handling
%%%===================================================================

test_config_json_and_errors(#{http_port := Port}) ->
    clear_images_env(),
    Handler = fun(_Method, Path, _Headers, _Body) ->
        case Path of
            <<"/info">> ->
                {500, [{"Content-Type", "text/plain"}], <<"upstream decode failure">>};
            _ ->
                {200, [{"Content-Type", "image/webp"}], ?SAMPLE_WEBP}
        end
    end,
    {MockPid, MockPort} = start_mock_http(Handler),
    try
        CfgJson = workerd_rpc_config:json_encode(#{
            <<"images">> => #{
                <<"enabled">> => true,
                <<"provider">> => <<"imgproxy">>,
                <<"endpoint">> => iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [MockPort])),
                <<"apiKey">> => <<"cfg-json-key">>
            }
        }),
        true = os:putenv("BINDINGS_CONFIG_JSON", binary_to_list(CfgJson)),

        {ok, Entry} = workerd_native_bindings:get_binding(<<"images">>),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, Entry)),

        %% Downstream 500 -> downstream_error
        {400, Err500} = http_json(post, Port, "/rpc/v1/native/images/info", #{
            <<"image_base64">> => base64:encode(?SAMPLE_PNG)
        }),
        ?assertEqual(<<"downstream_error">>, maps:get(<<"code">>, maps:get(<<"error">>, Err500))),

        %% Missing image input -> invalid_input
        {400, MissingErr} = http_json(post, Port, "/rpc/v1/native/images/info", #{}),
        ?assertEqual(<<"invalid_input">>, maps:get(<<"code">>, maps:get(<<"error">>, MissingErr))),

        %% Invalid base64 -> invalid_input
        {400, BadB64Err} = http_json(post, Port, "/rpc/v1/native/images/transform", #{
            <<"image_base64">> => <<"!!!not-valid-base64!!!" >>
        }),
        ?assertEqual(<<"invalid_input">>, maps:get(<<"code">>, maps:get(<<"error">>, BadB64Err))),

        %% Unsupported op -> unsupported_op
        {400, BadOpErr} = http_json(post, Port, "/rpc/v1/native/images/nonexistent", #{}),
        ?assertEqual(<<"unsupported_op">>, maps:get(<<"code">>, maps:get(<<"error">>, BadOpErr))),

        %% GET /rpc/v1/native/images/status -> 200
        {200, _, StatusBin} = http_req(get, Port, "/rpc/v1/native/images/status", [], <<>>),
        {ok, StatusJson} = workerd_rpc_config:json_decode(StatusBin),
        ?assertEqual(true, maps:get(<<"ok">>, StatusJson))
    after
        MockPid ! stop,
        clear_images_env()
    end.

%%%===================================================================
%%% Helpers
%%%===================================================================

clear_images_env() ->
    _ = os:unsetenv("BINDINGS_CONFIG_JSON"),
    _ = os:unsetenv("BINDING_IMAGES_ENABLED"),
    _ = os:unsetenv("BINDING_IMAGES_ENDPOINT"),
    _ = os:unsetenv("BINDING_IMAGES_PROVIDER"),
    _ = os:unsetenv("BINDING_IMAGES_API_KEY"),
    _ = os:unsetenv("BINDING_IMAGES_TIMEOUT_MS"),
    _ = os:unsetenv("BINDING_IMAGES_INSECURE_TLS"),
    ok.

http_json(Method, Port, Path, BodyMap) ->
    {Headers, BodyBin} = case BodyMap of
        undefined -> {[], <<>>};
        M -> {[{"content-type", "application/json"}], workerd_rpc_config:json_encode(M)}
    end,
    {Status, _RespHdrs, RespBin} = http_req(Method, Port, Path, Headers, BodyBin),
    {ok, Decoded} = workerd_rpc_config:json_decode(RespBin),
    {Status, Decoded}.

http_req(Method, Port, Path, Headers, Body) ->
    Url = lists:flatten(io_lib:format("http://127.0.0.1:~p~s", [Port, Path])),
    Req = case Method of
        M when M =:= get; M =:= delete; M =:= head -> {Url, Headers};
        _ ->
            CT = proplists:get_value("content-type", Headers, "application/octet-stream"),
            {Url, Headers, CT, Body}
    end,
    {ok, {{_, Status, _}, RespHeaders, RespBody}} =
        httpc:request(Method, Req, [{timeout, 5000}], [{body_format, binary}]),
    {Status, RespHeaders, RespBody}.

start_mock_http(HandlerFun) ->
    Parent = self(),
    Pid = spawn(fun() ->
        {ok, LSock} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}]),
        {ok, Port} = inet:port(LSock),
        Parent ! {mock_ready, self(), Port},
        mock_accept_loop(LSock, HandlerFun),
        gen_tcp:close(LSock)
    end),
    receive
        {mock_ready, Pid, Port} -> {Pid, Port}
    after 3000 ->
        error(mock_http_start_timeout)
    end.

mock_accept_loop(LSock, HandlerFun) ->
    receive
        stop -> ok
    after 0 ->
        case gen_tcp:accept(LSock, 50) of
            {ok, Sock} ->
                spawn(fun() -> handle_mock_conn(Sock, HandlerFun) end),
                mock_accept_loop(LSock, HandlerFun);
            {error, timeout} ->
                mock_accept_loop(LSock, HandlerFun);
            {error, _} ->
                ok
        end
    end.

handle_mock_conn(Sock, HandlerFun) ->
    case recv_http_request(Sock, <<>>) of
        {ok, Method, Path, Headers, Body} ->
            {Status, RespHdrs, RespBody} = HandlerFun(Method, Path, Headers, Body),
            HdrLines = [
                io_lib:format("~s: ~s\r\n", [K, V])
                || {K, V} <- RespHdrs
            ],
            Resp = iolist_to_binary([
                io_lib:format("HTTP/1.1 ~B OK\r\n", [Status]),
                HdrLines,
                io_lib:format("Content-Length: ~B\r\nConnection: close\r\n\r\n", [byte_size(RespBody)]),
                RespBody
            ]),
            _ = gen_tcp:send(Sock, Resp),
            gen_tcp:close(Sock);
        _ ->
            gen_tcp:close(Sock)
    end.

recv_http_request(Sock, Buf) ->
    case binary:split(Buf, <<"\r\n\r\n">>) of
        [HdrBlock, Rest] ->
            [ReqLine | HdrLines] = binary:split(HdrBlock, <<"\r\n">>, [global]),
            [Method, Path | _] = binary:split(ReqLine, <<" ">>, [global]),
            Headers = lists:foldl(
                fun(Line, Acc) ->
                    case binary:split(Line, <<":">>) of
                        [K, V] ->
                            Acc#{string:lowercase(string:trim(K)) => string:trim(V)};
                        _ ->
                            Acc
                    end
                end,
                #{},
                HdrLines
            ),
            CL = workerd_rpc_config:to_integer(maps:get(<<"content-length">>, Headers, <<"0">>), 0),
            case read_exact(Sock, Rest, CL) of
                {ok, Body} -> {ok, Method, Path, Headers, Body};
                Err -> Err
            end;
        [_] ->
            case gen_tcp:recv(Sock, 0, 2000) of
                {ok, Chunk} -> recv_http_request(Sock, <<Buf/binary, Chunk/binary>>);
                Err -> Err
            end
    end.

read_exact(_Sock, Buf, CL) when byte_size(Buf) >= CL ->
    <<Body:CL/binary, _/binary>> = Buf,
    {ok, Body};
read_exact(Sock, Buf, CL) ->
    case gen_tcp:recv(Sock, 0, 2000) of
        {ok, Chunk} -> read_exact(Sock, <<Buf/binary, Chunk/binary>>, CL);
        Err -> Err
    end.
