-module(workerd_binding_media_tests).
-include_lib("eunit/include/eunit.hrl").

%%%===================================================================
%%% Cloudflare Media Transformations Binding EUnit Suite
%%%===================================================================

media_binding_test_() ->
    {setup,
     fun() ->
         clear_media_env(),
         _ = application:load(workerd_rpc),
         application:set_env(workerd_rpc, tcp_port, 0),
         application:set_env(workerd_rpc, http_port, 0),
         application:set_env(workerd_rpc, auth_token, <<>>),
         application:set_env(workerd_rpc, federation_peers, []),
         {ok, _} = application:ensure_all_started(workerd_rpc),
         #{http_port => workerd_rpc_http:port()}
     end,
     fun(_Ctx) ->
         clear_media_env(),
         application:stop(workerd_rpc)
     end,
     fun(Ctx) ->
         [
             {"Auto-discovery, info/0 metadata & live downstream_configured status",
              fun() -> test_autodiscovery_and_info(Ctx) end},
             {"Returns 412 downstream_not_configured when endpoint unset & 403 when disabled",
              fun() -> test_unconfigured_and_disabled(Ctx) end},
             {"Real HTTP transform & probe against mock FFmpeg downstream (JSON + binary)",
              fun() -> test_ffmpeg_downstream_roundtrip(Ctx) end},
             {"Mux & Livepeer provider routing, Basic auth & BINDINGS_CONFIG_JSON fallback",
              fun() -> test_mux_livepeer_and_config_json(Ctx) end},
             {"Validation errors and downstream 500 error propagation",
              fun() -> test_validation_and_downstream_errors(Ctx) end}
         ]
     end}.

%%%===================================================================
%%% 1. Auto-discovery & info/0
%%%===================================================================

test_autodiscovery_and_info(_Ctx) ->
    clear_media_env(),
    try
        Info = workerd_binding_media:info(),
        ?assertEqual(<<"media">>, maps:get(key, Info)),
        ?assertEqual(<<"Media Transformations">>, maps:get(name, Info)),
        ?assertEqual([<<"media">>], maps:get(wrangler_types, Info)),
        ?assertEqual(true, maps:get(requires_downstream, Info)),
        ?assertEqual(false, maps:get(downstream_configured, Info)),
        ?assertEqual(<<"ffmpeg">>, maps:get(downstream_provider, Info)),
        ?assert(byte_size(maps:get(downstream_hint, Info)) > 10),

        %% Auto-discovered by workerd_native_bindings
        {ok, Cat} = workerd_native_bindings:get_binding(<<"media">>),
        ?assertEqual(true, maps:get(<<"implemented">>, Cat)),
        ?assertEqual(true, maps:get(<<"requires_downstream">>, Cat)),
        ?assertEqual(false, maps:get(<<"downstream_configured">>, Cat)),
        ?assertEqual(<<"ffmpeg">>, maps:get(<<"downstream_provider">>, Cat)),

        %% Dynamically reflects endpoint & provider changes
        true = os:putenv("BINDING_MEDIA_ENDPOINT", "http://127.0.0.1:9999"),
        true = os:putenv("BINDING_MEDIA_PROVIDER", "mux"),
        {ok, Cat2} = workerd_native_bindings:get_binding(<<"media">>),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, Cat2)),
        ?assertEqual(<<"mux">>, maps:get(<<"downstream_provider">>, Cat2))
    after
        clear_media_env()
    end.

%%%===================================================================
%%% 2. Unconfigured 412 & Disabled 403
%%%===================================================================

test_unconfigured_and_disabled(#{http_port := Port}) ->
    clear_media_env(),
    try
        %% Direct RPC invoke -> downstream_not_configured
        {error, <<"downstream_not_configured">>, Msg} =
            workerd_native_bindings:invoke(<<"media">>, <<"transform">>, #{}, #{}),
        ?assertNotEqual(nomatch, binary:match(Msg, <<"BINDING_MEDIA_ENDPOINT">>)),

        %% HTTP JSON POST /transform -> 412
        {412, _, Resp1} = http_json(post, Port, "/rpc/v1/native/media/transform", #{
            <<"media_base64">> => base64:encode(<<"fake-mp4">>),
            <<"output">> => #{<<"mode">> => <<"video">>}
        }),
        ?assertEqual(false, maps:get(<<"ok">>, Resp1)),
        ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, Resp1))),

        %% HTTP binary POST /transform -> 412
        {412, _, BinErr} = http_raw(
            post, Port, "/rpc/v1/native/media/transform",
            [], "video/mp4", <<"raw-video-bytes">>
        ),
        {ok, BinErrMap} = workerd_rpc_config:json_decode(BinErr),
        ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, BinErrMap))),

        %% HTTP JSON POST /probe -> 412
        {412, _, Resp2} = http_json(post, Port, "/rpc/v1/native/media/probe", #{
            <<"source_url">> => <<"https://example.com/clip.mp4">>
        }),
        ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, Resp2))),

        %% Disabled via BINDING_MEDIA_ENABLED=false -> 403 binding_disabled
        true = os:putenv("BINDING_MEDIA_ENABLED", "false"),
        {403, _, DisResp} = http_json(post, Port, "/rpc/v1/native/media/transform", #{}),
        ?assertEqual(false, maps:get(<<"ok">>, DisResp)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, DisResp)))
    after
        clear_media_env()
    end.

%%%===================================================================
%%% 3. Real HTTP Downstream Roundtrip (FFmpeg Mock Server)
%%%===================================================================

test_ffmpeg_downstream_roundtrip(#{http_port := Port}) ->
    clear_media_env(),
    Self = self(),
    MockHandler = fun(Method, Path, Hdrs, Body) ->
        Self ! {mock_media_req, Method, Path, Hdrs, Body},
        case Path of
            <<"/transform">> ->
                Mode = maps:get(<<"x-media-mode">>, Hdrs, <<"video">>),
                case Mode of
                    <<"frame">> ->
                        {200,
                         [{<<"Content-Type">>, <<"image/jpeg">>}, {<<"X-Media-Width">>, <<"640">>}, {<<"X-Media-Height">>, <<"360">>}],
                         <<16#FF, 16#D8, 16#FF, "mock-jpeg-frame">>};
                    <<"audio">> ->
                        {200,
                         [{<<"Content-Type">>, <<"audio/mpeg">>}],
                         <<"ID3-mock-mp3-audio">>};
                    _ ->
                        {200,
                         [{<<"Content-Type">>, <<"video/mp4">>}],
                         <<"ftyp-mock-mp4-output">>}
                end;
            <<"/probe">> ->
                ProbeJson = workerd_rpc_config:json_encode(#{
                    <<"duration">> => 12.5,
                    <<"width">> => 1920,
                    <<"height">> => 1080,
                    <<"codec">> => <<"h264">>,
                    <<"format">> => <<"mp4">>
                }),
                {200, [{<<"Content-Type">>, <<"application/json">>}], ProbeJson};
            _ ->
                {404, [{<<"Content-Type">>, <<"text/plain">>}], <<"not found">>}
        end
    end,
    {MockPid, MockPort} = start_mock_http(MockHandler),
    try
        Endpoint = "http://127.0.0.1:" ++ integer_to_list(MockPort),
        true = os:putenv("BINDING_MEDIA_ENDPOINT", Endpoint),
        true = os:putenv("BINDING_MEDIA_PROVIDER", "ffmpeg"),
        true = os:putenv("BINDING_MEDIA_API_KEY", "secret-media-key"),

        %% 3a. JSON RPC transform (frame extraction -> binary JPEG response from downstream)
        InputBytes = <<"source-mp4-stream-payload">>,
        {200, _, FrameResp} = http_json(post, Port, "/rpc/v1/native/media/transform", #{
            <<"media_base64">> => base64:encode(InputBytes),
            <<"content_type">> => <<"video/mp4">>,
            <<"transforms">> => [#{<<"width">> => 640, <<"height">> => 360, <<"fit">> => <<"contain">>}],
            <<"output">> => #{<<"mode">> => <<"frame">>, <<"format">> => <<"jpeg">>, <<"time">> => <<"5s">>}
        }),
        ?assertEqual(true, maps:get(<<"ok">>, FrameResp)),
        FrameRes = maps:get(<<"result">>, FrameResp),
        ?assertEqual(<<"image/jpeg">>, maps:get(<<"content_type">>, FrameRes)),
        ?assertEqual(<<"frame">>, maps:get(<<"mode">>, FrameRes)),
        ?assertEqual(<<"ffmpeg">>, maps:get(<<"provider">>, FrameRes)),
        ?assertEqual(<<16#FF, 16#D8, 16#FF, "mock-jpeg-frame">>, base64:decode(maps:get(<<"data_base64">>, FrameRes))),
        ?assertEqual(<<"640">>, maps:get(<<"width">>, maps:get(<<"metadata">>, FrameRes))),

        %% Assert downstream received exact headers & JSON body
        receive
            {mock_media_req, <<"POST">>, <<"/transform">>, ReqHdrs1, ReqBody1} ->
                ?assertEqual(<<"Bearer secret-media-key">>, maps:get(<<"authorization">>, ReqHdrs1)),
                ?assertEqual(<<"secret-media-key">>, maps:get(<<"x-api-key">>, ReqHdrs1)),
                ?assertEqual(<<"ffmpeg">>, maps:get(<<"x-media-provider">>, ReqHdrs1)),
                ?assertEqual(<<"frame">>, maps:get(<<"x-media-mode">>, ReqHdrs1)),
                {ok, ReqJson1} = workerd_rpc_config:json_decode(ReqBody1),
                ?assertEqual([#{<<"width">> => 640, <<"height">> => 360, <<"fit">> => <<"contain">>}],
                             maps:get(<<"transforms">>, ReqJson1)),
                ?assertEqual(<<"5s">>, maps:get(<<"time">>, maps:get(<<"output">>, ReqJson1)))
        after 2000 ->
            error(missing_mock_transform_request)
        end,

        %% 3b. Binary streaming HTTP transform (audio extraction -> direct raw binary response)
        {200, AudioRespHdrs, AudioBody} = http_raw(
            post, Port, "/rpc/v1/native/media/transform",
            [
                {"x-media-transforms", "[{\"width\":1280}]"},
                {"x-media-output", "{\"mode\":\"audio\",\"format\":\"mp3\"}"}
            ],
            "video/mp4",
            <<"raw-binary-mp4-input">>
        ),
        ?assertEqual(<<"ID3-mock-mp3-audio">>, AudioBody),
        ?assertEqual("audio/mpeg", proplists:get_value("content-type", AudioRespHdrs)),
        ?assertEqual("ffmpeg", proplists:get_value("x-media-provider", AudioRespHdrs)),
        ?assertEqual("audio", proplists:get_value("x-media-mode", AudioRespHdrs)),

        receive
            {mock_media_req, <<"POST">>, <<"/transform">>, ReqHdrs2, ReqBody2} ->
                ?assertEqual(<<"raw-binary-mp4-input">>, ReqBody2),
                ?assertEqual(<<"video/mp4">>, maps:get(<<"content-type">>, ReqHdrs2)),
                ?assertEqual(<<"audio">>, maps:get(<<"x-media-mode">>, ReqHdrs2))
        after 2000 ->
            error(missing_mock_binary_transform_request)
        end,

        %% 3c. JSON probe with source_url
        {200, _, ProbeResp} = http_json(post, Port, "/rpc/v1/native/media/probe", #{
            <<"source_url">> => <<"https://cdn.example.com/demo.mp4">>
        }),
        ?assertEqual(true, maps:get(<<"ok">>, ProbeResp)),
        ProbeRes = maps:get(<<"result">>, ProbeResp),
        ?assertEqual(1920, maps:get(<<"width">>, ProbeRes)),
        ?assertEqual(1080, maps:get(<<"height">>, ProbeRes)),
        ?assertEqual(<<"h264">>, maps:get(<<"codec">>, ProbeRes)),
        ?assertEqual(<<"ffmpeg">>, maps:get(<<"provider">>, ProbeRes)),

        receive
            {mock_media_req, <<"POST">>, <<"/probe">>, _, _} -> ok
        after 2000 ->
            error(missing_mock_probe_request)
        end,

        %% 3d. Binary probe
        {200, _, BinProbeRaw} = http_raw(post, Port, "/rpc/v1/native/media/probe", [], "video/mp4", <<"mp4-probe-bytes">>),
        {ok, BinProbeJson} = workerd_rpc_config:json_decode(BinProbeRaw),
        ?assertEqual(true, maps:get(<<"ok">>, BinProbeJson)),
        ?assertEqual(12.5, maps:get(<<"duration">>, maps:get(<<"result">>, BinProbeJson))),
        receive
            {mock_media_req, <<"POST">>, <<"/probe">>, _, <<"mp4-probe-bytes">>} -> ok
        after 2000 ->
            error(missing_mock_binary_probe_request)
        end,

        %% 3e. GET /rpc/v1/native/media/info reports live stats
        {200, _, InfoResp} = http_json(get, Port, "/rpc/v1/native/media/info", undefined),
        ?assertEqual(true, maps:get(<<"ok">>, InfoResp)),
        Stats = maps:get(<<"stats">>, InfoResp),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, Stats)),
        ?assert(maps:get(<<"transforms_total">>, Stats) >= 2),
        ?assert(maps:get(<<"probes_total">>, Stats) >= 2)
    after
        MockPid ! stop,
        clear_media_env()
    end.

%%%===================================================================
%%% 4. Mux & Livepeer Providers + BINDINGS_CONFIG_JSON Fallback
%%%===================================================================

test_mux_livepeer_and_config_json(#{http_port := Port}) ->
    clear_media_env(),
    Self = self(),
    MockHandler = fun(Method, Path, Hdrs, Body) ->
        Self ! {provider_req, Method, Path, Hdrs, Body},
        Resp = workerd_rpc_config:json_encode(#{
            <<"data_base64">> => base64:encode(<<"transcoded-provider-video">>),
            <<"content_type">> => <<"video/mp4">>,
            <<"metadata">> => #{<<"path">> => Path}
        }),
        {200, [{<<"Content-Type">>, <<"application/json">>}], Resp}
    end,
    {MockPid, MockPort} = start_mock_http(MockHandler),
    try
        EndpointBin = list_to_binary("http://127.0.0.1:" ++ integer_to_list(MockPort)),
        %% Configure Mux strictly via BINDINGS_CONFIG_JSON (no BINDING_MEDIA_ENDPOINT env var!)
        CfgJson = workerd_rpc_config:json_encode(#{
            <<"media">> => #{
                <<"enabled">> => true,
                <<"provider">> => <<"mux">>,
                <<"endpoint">> => EndpointBin,
                <<"apiKey">> => <<"tok-id:tok-secret">>
            }
        }),
        true = os:putenv("BINDINGS_CONFIG_JSON", binary_to_list(CfgJson)),

        {200, _, MuxResp} = http_json(post, Port, "/rpc/v1/native/media/transform", #{
            <<"source_url">> => <<"https://example.com/in.mp4">>,
            <<"output">> => #{<<"mode">> => <<"video">>, <<"format">> => <<"mp4">>}
        }),
        ?assertEqual(true, maps:get(<<"ok">>, MuxResp)),
        MuxRes = maps:get(<<"result">>, MuxResp),
        ?assertEqual(<<"mux">>, maps:get(<<"provider">>, MuxRes)),
        ?assertEqual(<<"transcoded-provider-video">>, base64:decode(maps:get(<<"data_base64">>, MuxRes))),

        ExpectedBasic = <<"Basic ", (base64:encode(<<"tok-id:tok-secret">>))/binary>>,
        receive
            {provider_req, <<"POST">>, <<"/video/v1/assets">>, MuxHdrs, _} ->
                ?assertEqual(ExpectedBasic, maps:get(<<"authorization">>, MuxHdrs))
        after 2000 ->
            error(missing_mux_request)
        end,

        %% Switch to Livepeer via env var override
        true = os:putenv("BINDING_MEDIA_PROVIDER", "livepeer"),
        true = os:putenv("BINDING_MEDIA_API_KEY", "lp-key-123"),
        {200, _, LpResp} = http_json(post, Port, "/rpc/v1/native/media/transform", #{
            <<"source_url">> => <<"https://example.com/in.mp4">>,
            <<"output">> => #{<<"mode">> => <<"video">>}
        }),
        ?assertEqual(<<"livepeer">>, maps:get(<<"provider">>, maps:get(<<"result">>, LpResp))),
        receive
            {provider_req, <<"POST">>, <<"/asset/transcode">>, LpHdrs, _} ->
                ?assertEqual(<<"Bearer lp-key-123">>, maps:get(<<"authorization">>, LpHdrs))
        after 2000 ->
            error(missing_livepeer_request)
        end
    after
        MockPid ! stop,
        clear_media_env()
    end.

%%%===================================================================
%%% 5. Validation & Downstream Error Handling
%%%===================================================================

test_validation_and_downstream_errors(#{http_port := Port}) ->
    clear_media_env(),
    MockHandler = fun(_Method, _Path, _Hdrs, _Body) ->
        {500, [{<<"Content-Type">>, <<"text/plain">>}], <<"ffmpeg crashed">>}
    end,
    {MockPid, MockPort} = start_mock_http(MockHandler),
    try
        true = os:putenv("BINDING_MEDIA_ENDPOINT", "http://127.0.0.1:" ++ integer_to_list(MockPort)),

        %% Invalid output mode
        {400, _, BadMode} = http_json(post, Port, "/rpc/v1/native/media/transform", #{
            <<"source_url">> => <<"https://example.com/a.mp4">>,
            <<"output">> => #{<<"mode">> => <<"hologram">>}
        }),
        ?assertEqual(<<"invalid_output_mode">>, maps:get(<<"code">>, maps:get(<<"error">>, BadMode))),

        %% Missing input
        {400, _, NoInput} = http_json(post, Port, "/rpc/v1/native/media/transform", #{
            <<"output">> => #{<<"mode">> => <<"video">>}
        }),
        ?assertEqual(<<"invalid_request">>, maps:get(<<"code">>, maps:get(<<"error">>, NoInput))),

        %% Downstream 500 error over JSON RPC
        {400, _, DownErr} = http_json(post, Port, "/rpc/v1/native/media/transform", #{
            <<"source_url">> => <<"https://example.com/a.mp4">>,
            <<"output">> => #{<<"mode">> => <<"video">>}
        }),
        ?assertEqual(<<"downstream_error">>, maps:get(<<"code">>, maps:get(<<"error">>, DownErr))),

        %% Downstream 500 error over binary HTTP -> 502
        {502, _, DownBinErr} = http_raw(
            post, Port, "/rpc/v1/native/media/transform",
            [], "video/mp4", <<"bytes">>
        ),
        {ok, DownBinMap} = workerd_rpc_config:json_decode(DownBinErr),
        ?assertEqual(<<"downstream_error">>, maps:get(<<"code">>, maps:get(<<"error">>, DownBinMap)))
    after
        MockPid ! stop,
        clear_media_env()
    end.

%%%===================================================================
%%% Test Helpers & Local Erlang HTTP Mock Server
%%%===================================================================

clear_media_env() ->
    _ = os:unsetenv("BINDING_MEDIA_ENDPOINT"),
    _ = os:unsetenv("BINDING_MEDIA_PROVIDER"),
    _ = os:unsetenv("BINDING_MEDIA_API_KEY"),
    _ = os:unsetenv("BINDING_MEDIA_TIMEOUT_MS"),
    _ = os:unsetenv("BINDING_MEDIA_ENABLED"),
    _ = os:unsetenv("BINDINGS_CONFIG_JSON"),
    ok.

http_json(Method, Port, Path, BodyMap) ->
    {Status, Hdrs, Raw} = case BodyMap of
        undefined ->
            http_raw(Method, Port, Path, [], "", <<>>);
        _ ->
            http_raw(Method, Port, Path, [], "application/json", workerd_rpc_config:json_encode(BodyMap))
    end,
    {ok, Dec} = workerd_rpc_config:json_decode(Raw),
    {Status, Hdrs, Dec}.

http_raw(get, Port, Path, Hdrs, _CT, _Body) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    {ok, {{_, Status, _}, RespHdrs, RespBody}} =
        httpc:request(get, {Url, Hdrs}, [{timeout, 5000}], [{body_format, binary}]),
    {Status, RespHdrs, RespBody};
http_raw(Method, Port, Path, Hdrs, CT, Body) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    {ok, {{_, Status, _}, RespHdrs, RespBody}} =
        httpc:request(Method, {Url, Hdrs, CT, Body}, [{timeout, 5000}], [{body_format, binary}]),
    {Status, RespHdrs, RespBody}.

start_mock_http(Handler) ->
    {ok, LSock} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(LSock),
    Pid = spawn(fun() -> mock_accept_loop(LSock, Handler) end),
    {Pid, Port}.

mock_accept_loop(LSock, Handler) ->
    receive
        stop ->
            gen_tcp:close(LSock)
    after 0 ->
        case gen_tcp:accept(LSock, 100) of
            {ok, Sock} ->
                spawn(fun() -> handle_mock_conn(Sock, Handler) end),
                mock_accept_loop(LSock, Handler);
            {error, timeout} ->
                mock_accept_loop(LSock, Handler);
            {error, _} ->
                ok
        end
    end.

handle_mock_conn(Sock, Handler) ->
    try
        case read_http_request(Sock, <<>>) of
            {ok, Method, Path, Hdrs, Body} ->
                {Status, RespHdrs, RespBody} = Handler(Method, Path, Hdrs, Body),
                HdrLines = [[K, <<": ">>, V, <<"\r\n">>] || {K, V} <- RespHdrs],
                Resp = [
                    <<"HTTP/1.1 ">>, integer_to_binary(Status), <<" OK\r\n">>,
                    HdrLines,
                    <<"Content-Length: ">>, integer_to_binary(byte_size(RespBody)), <<"\r\n">>,
                    <<"Connection: close\r\n\r\n">>,
                    RespBody
                ],
                _ = gen_tcp:send(Sock, Resp);
            error ->
                ok
        end
    after
        gen_tcp:close(Sock)
    end.

read_http_request(Sock, Buf) ->
    case binary:split(Buf, <<"\r\n\r\n">>) of
        [HeadBin, Rest] ->
            [ReqLine | HdrLines] = binary:split(HeadBin, <<"\r\n">>, [global]),
            [Method, RawPath | _] = binary:split(ReqLine, <<" ">>, [global]),
            [Path | _] = binary:split(RawPath, <<"?">>),
            Hdrs = lists:foldl(
                fun(Line, Acc) ->
                    case binary:split(Line, <<":">>) of
                        [K, V] -> Acc#{string:lowercase(string:trim(K)) => string:trim(V)};
                        _ -> Acc
                    end
                end,
                #{},
                HdrLines
            ),
            CL = workerd_rpc_config:to_integer(maps:get(<<"content-length">>, Hdrs, <<"0">>), 0),
            Body = read_exact_body(Sock, Rest, CL),
            {ok, Method, Path, Hdrs, Body};
        [_] ->
            case gen_tcp:recv(Sock, 0, 2000) of
                {ok, Chunk} -> read_http_request(Sock, <<Buf/binary, Chunk/binary>>);
                _ -> error
            end
    end.

read_exact_body(_Sock, Buf, CL) when byte_size(Buf) >= CL ->
    binary:part(Buf, 0, CL);
read_exact_body(Sock, Buf, CL) ->
    case gen_tcp:recv(Sock, 0, 2000) of
        {ok, Chunk} -> read_exact_body(Sock, <<Buf/binary, Chunk/binary>>, CL);
        _ -> Buf
    end.
