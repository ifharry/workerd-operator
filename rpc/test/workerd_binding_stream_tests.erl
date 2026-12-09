-module(workerd_binding_stream_tests).
-include_lib("eunit/include/eunit.hrl").

%%%===================================================================
%%% Cloudflare Stream Native Binding EUnit Suite
%%%===================================================================

stream_binding_test_() ->
    {setup,
     fun() ->
         clear_stream_env(),
         _ = application:load(workerd_rpc),
         application:set_env(workerd_rpc, tcp_port, 0),
         application:set_env(workerd_rpc, http_port, 0),
         application:set_env(workerd_rpc, auth_token, <<>>),
         {ok, _} = application:ensure_all_started(workerd_rpc),
         #{http_port => workerd_rpc_http:port()}
     end,
     fun(_Ctx) ->
         clear_stream_env(),
         application:stop(workerd_rpc)
     end,
     fun(Ctx) ->
         [
             {"Auto-discovery, catalog metadata & 412 downstream_not_configured when unset",
              fun() -> test_unconfigured_and_catalog(Ctx) end},
             {"Disabled binding returns 403 binding_disabled",
              fun() -> test_disabled_binding(Ctx) end},
             {"Mux downstream connector end-to-end (upload, get, list, update, delete, direct upload, sign, live input, watermarks)",
              fun() -> test_mux_downstream_e2e(Ctx) end},
             {"Raw binary HTTP upload proxies to downstream and returns 412 when unconfigured",
              fun() -> test_raw_binary_upload(Ctx) end},
             {"Multi-provider protocol translation (MediaMTX, Livepeer, S3+HLS) & BINDINGS_CONFIG_JSON",
              fun() -> test_multi_provider_and_json_config(Ctx) end}
         ]
     end}.

%%%===================================================================
%%% 1. Auto-Discovery & 412 Unconfigured Guard
%%%===================================================================

test_unconfigured_and_catalog(#{http_port := Port}) ->
    clear_stream_env(),
    {ok, _} = workerd_native_bindings:refresh(),

    %% Info callback directly reports downstream metadata
    Info = workerd_binding_stream:info(),
    ?assertEqual(<<"stream">>, maps:get(key, Info)),
    ?assertEqual(true, maps:get(requires_downstream, Info)),
    ?assertEqual(false, maps:get(downstream_configured, Info)),
    ?assertEqual(<<"mux">>, maps:get(downstream_provider, Info)),
    ?assertNotEqual(<<>>, maps:get(downstream_hint, Info)),

    %% Auto-discovered in workerd_native_bindings catalog
    {ok, Entry} = workerd_native_bindings:get_binding(<<"stream">>),
    ?assertEqual(true, maps:get(<<"implemented">>, Entry)),
    ?assertEqual(true, maps:get(<<"requires_downstream">>, Entry)),
    ?assertEqual(false, maps:get(<<"downstream_configured">>, Entry)),
    ?assertEqual(<<"mux">>, maps:get(<<"downstream_provider">>, Entry)),
    ?assertNotEqual(<<>>, maps:get(<<"downstream_hint">>, Entry)),

    %% Every op returns HTTP 412 downstream_not_configured when unconfigured
    lists:foreach(
        fun({Op, Payload}) ->
            {Status, Resp} = http_json(post, Port, "/rpc/v1/native/stream/" ++ Op, Payload),
            ?assertEqual(412, Status),
            ?assertEqual(false, maps:get(<<"ok">>, Resp)),
            Err = maps:get(<<"error">>, Resp),
            ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, Err)),
            ?assert(binary:match(maps:get(<<"message">>, Err), <<"BINDING_STREAM_ENDPOINT">>) =/= nomatch)
        end,
        [
            {"list", <<"{}">>},
            {"upload", <<"{\"url\":\"https://cdn.example.com/clip.mp4\"}">>},
            {"get", <<"{\"uid\":\"vid-1\"}">>},
            {"delete", <<"{\"uid\":\"vid-1\"}">>},
            {"create_direct_upload", <<"{\"maxDurationSeconds\":600}">>},
            {"create_live_input", <<"{\"meta\":{\"name\":\"live\"}}">>}
        ]
    ),

    %% Direct Erlang invoke also returns downstream_not_configured
    {error, <<"downstream_not_configured">>, _} =
        workerd_native_bindings:invoke(<<"stream">>, <<"list">>, #{}, #{}).

%%%===================================================================
%%% 2. Disabled Binding Guard (403)
%%%===================================================================

test_disabled_binding(#{http_port := Port}) ->
    clear_stream_env(),
    try
        true = os:putenv("BINDING_STREAM_ENDPOINT", "http://127.0.0.1:9"),
        true = os:putenv("BINDING_STREAM_ENABLED", "false"),
        {403, Resp} = http_json(post, Port, "/rpc/v1/native/stream/list", <<"{}">>),
        ?assertEqual(false, maps:get(<<"ok">>, Resp)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, Resp)))
    after
        clear_stream_env()
    end.

%%%===================================================================
%%% 3. Mux Downstream Connector End-to-End (Real Local HTTP Server)
%%%===================================================================

test_mux_downstream_e2e(#{http_port := Port}) ->
    clear_stream_env(),
    {MockPid, MockPort, StateTab} = start_mock_stream_server(),
    try
        Endpoint = lists:flatten(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        true = os:putenv("BINDING_STREAM_PROVIDER", "mux"),
        true = os:putenv("BINDING_STREAM_ENDPOINT", Endpoint),
        true = os:putenv("BINDING_STREAM_API_KEY", "mux-tok-id:mux-tok-secret"),

        %% Live catalog now reports downstream_configured => true
        {ok, Entry} = workerd_native_bindings:get_binding(<<"stream">>),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, Entry)),
        ?assertEqual(<<"mux">>, maps:get(<<"downstream_provider">>, Entry)),

        %% 1. Upload video by URL -> POST /video/v1/assets
        {200, UpResp} = http_json(post, Port, "/rpc/v1/native/stream/upload",
            workerd_rpc_config:json_encode(#{
                <<"url">> => <<"https://storage.example.com/demo.mp4">>,
                <<"meta">> => #{<<"title">> => <<"Demo Video">>}
            })),
        ?assertEqual(true, maps:get(<<"ok">>, UpResp)),
        UpRes = maps:get(<<"result">>, UpResp),
        Uid = maps:get(<<"uid">>, UpRes),
        ?assertNotEqual(<<>>, Uid),
        ?assertEqual(true, maps:get(<<"readyToStream">>, UpRes)),
        ?assertEqual(<<"mux">>, maps:get(<<"provider">>, UpRes)),
        ?assertEqual(<<"Demo Video">>, maps:get(<<"title">>, maps:get(<<"meta">>, UpRes))),
        HlsUrl = maps:get(<<"hls">>, maps:get(<<"playback">>, UpRes)),
        ?assert(binary:match(HlsUrl, <<"https://stream.mux.com/">>) =/= nomatch),

        %% Verify Mux Basic Auth header was sent
        [{last_auth, AuthHdr}] = ets:lookup(StateTab, last_auth),
        ExpectedBasic = <<"Basic ", (base64:encode(<<"mux-tok-id:mux-tok-secret">>))/binary>>,
        ?assertEqual(ExpectedBasic, AuthHdr),

        %% 2. Get video -> GET /video/v1/assets/:uid
        {200, GetResp} = http_json(post, Port, "/rpc/v1/native/stream/get",
            workerd_rpc_config:json_encode(#{<<"uid">> => Uid})),
        ?assertEqual(Uid, maps:get(<<"uid">>, maps:get(<<"result">>, GetResp))),

        %% 404 on unknown video
        {404, MissingResp} = http_json(post, Port, "/rpc/v1/native/stream/video_get",
            workerd_rpc_config:json_encode(#{<<"uid">> => <<"does-not-exist">>})),
        ?assertEqual(<<"not_found">>, maps:get(<<"code">>, maps:get(<<"error">>, MissingResp))),

        %% 3. Update video -> PATCH /video/v1/assets/:uid
        {200, PatchResp} = http_json(post, Port, "/rpc/v1/native/stream/video_update",
            workerd_rpc_config:json_encode(#{<<"uid">> => Uid, <<"meta">> => #{<<"title">> => <<"Updated">>}})),
        ?assertEqual(<<"Updated">>, maps:get(<<"title">>, maps:get(<<"meta">>, maps:get(<<"result">>, PatchResp)))),

        %% 4. List videos -> GET /video/v1/assets?limit=10
        {200, ListResp} = http_json(post, Port, "/rpc/v1/native/stream/list",
            workerd_rpc_config:json_encode(#{<<"limit">> => 10})),
        ListRes = maps:get(<<"result">>, ListResp),
        ?assertEqual(1, maps:get(<<"total">>, ListRes)),
        ?assertEqual(1, length(maps:get(<<"videos">>, ListRes))),

        %% 5. Create signed playback JWT -> POST /video/v1/assets/:uid/playback-ids
        {200, SignResp} = http_json(post, Port, "/rpc/v1/native/stream/video_sign",
            workerd_rpc_config:json_encode(#{<<"uid">> => Uid, <<"expiresIn">> => 600, <<"downloadable">> => true})),
        SignRes = maps:get(<<"result">>, SignResp),
        Token = maps:get(<<"token">>, SignRes),
        [HdrB64, BodyB64, SigB64] = binary:split(Token, <<".">>, [global]),
        ExpectedSig = base64:encode(
            crypto:mac(hmac, sha256, <<"mux-tok-id:mux-tok-secret">>, <<HdrB64/binary, ".", BodyB64/binary>>),
            #{mode => urlsafe, padding => false}
        ),
        ?assertEqual(ExpectedSig, SigB64),

        %% 6. Create direct upload -> POST /video/v1/uploads
        {200, DirResp} = http_json(post, Port, "/rpc/v1/native/stream/create_direct_upload",
            workerd_rpc_config:json_encode(#{<<"maxDurationSeconds">> => 900, <<"corsOrigin">> => <<"https://app.test">>})),
        DirRes = maps:get(<<"result">>, DirResp),
        ?assertNotEqual(<<>>, maps:get(<<"uid">>, DirRes)),
        ?assert(binary:match(maps:get(<<"uploadURL">>, DirRes), <<"https://direct-upload.mux.test/">>) =/= nomatch),

        %% 7. Create / Get / List / Delete Live Input -> /video/v1/live-streams
        {200, LiveResp} = http_json(post, Port, "/rpc/v1/native/stream/create_live_input",
            workerd_rpc_config:json_encode(#{<<"meta">> => #{<<"name">> => <<"Main Stage">>}})),
        LiveRes = maps:get(<<"result">>, LiveResp),
        LiveUid = maps:get(<<"uid">>, LiveRes),
        ?assertNotEqual(<<>>, LiveUid),
        Rtmps = maps:get(<<"rtmps">>, LiveRes),
        ?assertEqual(<<"rtmps://global-live.mux.com:443/app">>, maps:get(<<"url">>, Rtmps)),
        ?assertNotEqual(<<>>, maps:get(<<"streamKey">>, Rtmps)),

        {200, LiveGetResp} = http_json(post, Port, "/rpc/v1/native/stream/live_input_get",
            workerd_rpc_config:json_encode(#{<<"uid">> => LiveUid})),
        ?assertEqual(LiveUid, maps:get(<<"uid">>, maps:get(<<"result">>, LiveGetResp))),

        {200, LiveListResp} = http_json(post, Port, "/rpc/v1/native/stream/live_input_list", <<"{}">>),
        ?assertEqual(1, maps:get(<<"total">>, maps:get(<<"result">>, LiveListResp))),

        {200, LiveDelResp} = http_json(post, Port, "/rpc/v1/native/stream/live_input_delete",
            workerd_rpc_config:json_encode(#{<<"uid">> => LiveUid})),
        ?assertEqual(true, maps:get(<<"deleted">>, maps:get(<<"result">>, LiveDelResp))),

        %% 8. Watermarks create / list / delete -> /video/v1/watermarks
        {200, WmCreateResp} = http_json(post, Port, "/rpc/v1/native/stream/watermarks_create",
            workerd_rpc_config:json_encode(#{<<"name">> => <<"Logo">>, <<"opacity">> => 0.8})),
        WmUid = maps:get(<<"uid">>, maps:get(<<"result">>, WmCreateResp)),
        {200, WmListResp} = http_json(post, Port, "/rpc/v1/native/stream/watermarks_list", <<"{}">>),
        ?assertEqual(1, maps:get(<<"total">>, maps:get(<<"result">>, WmListResp))),
        {200, WmDelResp} = http_json(post, Port, "/rpc/v1/native/stream/watermarks_delete",
            workerd_rpc_config:json_encode(#{<<"uid">> => WmUid})),
        ?assertEqual(true, maps:get(<<"deleted">>, maps:get(<<"result">>, WmDelResp))),

        %% 9. Delete video -> DELETE /video/v1/assets/:uid
        {200, DelResp} = http_json(post, Port, "/rpc/v1/native/stream/delete",
            workerd_rpc_config:json_encode(#{<<"uid">> => Uid})),
        ?assertEqual(true, maps:get(<<"deleted">>, maps:get(<<"result">>, DelResp))),

        %% Verify stats counter incremented
        Stats = workerd_binding_stream:stats(),
        ?assert(maps:get(<<"requests_total">>, Stats) >= 10)
    after
        clear_stream_env(),
        stop_mock_server(MockPid, StateTab)
    end.

%%%===================================================================
%%% 4. Raw Binary HTTP Upload
%%%===================================================================

test_raw_binary_upload(#{http_port := Port}) ->
    clear_stream_env(),
    %% Unconfigured raw upload returns 412
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/rpc/v1/native/stream/upload",
    {ok, {{_, 412, _}, _, Body412}} =
        httpc:request(post, {Url, [], "video/mp4", <<"FAKE_MP4_BYTES">>}, [{timeout, 5000}], [{body_format, binary}]),
    {ok, Dec412} = workerd_rpc_config:json_decode(Body412),
    ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, Dec412))),

    %% Configured raw upload proxies binary payload as base64 to downstream
    {MockPid, MockPort, StateTab} = start_mock_stream_server(),
    try
        true = os:putenv("BINDING_STREAM_ENDPOINT", lists:flatten(io_lib:format("http://127.0.0.1:~p", [MockPort]))),
        true = os:putenv("BINDING_STREAM_API_KEY", "raw-upload-key"),
        Hdrs = [{"x-stream-meta", "{\"meta\":{\"title\":\"Raw Clip\"}}"}],
        {ok, {{_, 200, _}, _, Body200}} =
            httpc:request(post, {Url, Hdrs, "video/mp4", <<"FAKE_MP4_BYTES">>}, [{timeout, 5000}], [{body_format, binary}]),
        {ok, Dec200} = workerd_rpc_config:json_decode(Body200),
        ?assertEqual(true, maps:get(<<"ok">>, Dec200)),
        Res = maps:get(<<"result">>, Dec200),
        ?assertEqual(<<"Raw Clip">>, maps:get(<<"title">>, maps:get(<<"meta">>, Res)))
    after
        clear_stream_env(),
        stop_mock_server(MockPid, StateTab)
    end.

%%%===================================================================
%%% 5. Multi-Provider Protocol Translation & BINDINGS_CONFIG_JSON
%%%===================================================================

test_multi_provider_and_json_config(#{http_port := Port}) ->
    clear_stream_env(),
    {MockPid, MockPort, StateTab} = start_mock_stream_server(),
    EndpointBin = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [MockPort])),
    try
        %% MediaMTX configured strictly via BINDINGS_CONFIG_JSON (no BINDING_STREAM_ENDPOINT env)
        CfgJson = workerd_rpc_config:json_encode(#{
            <<"stream">> => #{
                <<"enabled">> => true,
                <<"provider">> => <<"mediamtx">>,
                <<"endpoint">> => EndpointBin,
                <<"apiKey">> => <<"mtx-secret">>
            }
        }),
        true = os:putenv("BINDINGS_CONFIG_JSON", binary_to_list(CfgJson)),
        {200, MtxLive} = http_json(post, Port, "/rpc/v1/native/stream/create_live_input",
            <<"{\"name\":\"cam-1\"}">>),
        ?assertEqual(<<"cam-1">>, maps:get(<<"uid">>, maps:get(<<"result">>, MtxLive))),
        ?assertEqual(<<"mediamtx">>, maps:get(<<"provider">>, maps:get(<<"result">>, MtxLive))),
        [{last_path, MtxPath}] = ets:lookup(StateTab, last_path),
        ?assertEqual(<<"/v3/config/paths/add/cam-1">>, MtxPath),

        %% Livepeer provider
        clear_stream_env(),
        true = os:putenv("BINDING_STREAM_PROVIDER", "livepeer"),
        true = os:putenv("BINDING_STREAM_ENDPOINT", binary_to_list(EndpointBin)),
        true = os:putenv("BINDING_STREAM_API_KEY", "lp-token"),
        {200, LpUp} = http_json(post, Port, "/rpc/v1/native/stream/upload",
            <<"{\"url\":\"https://cdn.example.com/lp.mp4\",\"name\":\"lp-clip\"}">>),
        ?assertEqual(<<"livepeer">>, maps:get(<<"provider">>, maps:get(<<"result">>, LpUp))),
        [{last_path, LpPath}] = ets:lookup(StateTab, last_path),
        ?assertEqual(<<"/asset/import">>, LpPath),

        %% S3+HLS / Generic Cloudflare Stream origin
        clear_stream_env(),
        true = os:putenv("BINDING_STREAM_PROVIDER", "s3_hls"),
        true = os:putenv("BINDING_STREAM_ENDPOINT", binary_to_list(EndpointBin)),
        true = os:putenv("BINDING_STREAM_API_KEY", "s3-hls-token"),
        {200, HlsDir} = http_json(post, Port, "/rpc/v1/native/stream/create_direct_upload",
            <<"{\"maxDurationSeconds\":300}">>),
        ?assertEqual(<<"s3_hls">>, maps:get(<<"provider">>, maps:get(<<"result">>, HlsDir))),
        [{last_path, HlsPath}] = ets:lookup(StateTab, last_path),
        ?assertEqual(<<"/stream/direct_upload">>, HlsPath)
    after
        clear_stream_env(),
        stop_mock_server(MockPid, StateTab)
    end.

%%%===================================================================
%%% Local Mock Downstream HTTP Server (Mux / MediaMTX / Livepeer / S3+HLS)
%%%===================================================================

start_mock_stream_server() ->
    Tab = ets:new(mock_stream_downstream, [public, set]),
    ets:insert(Tab, {seq, 0}),
    {ok, LSock} = gen_tcp:listen(0, [binary, {packet, http_bin}, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(LSock),
    Pid = spawn(fun() -> accept_loop(LSock, Tab) end),
    {Pid, Port, Tab}.

stop_mock_server(Pid, Tab) ->
    exit(Pid, kill),
    try ets:delete(Tab) catch _:_ -> ok end,
    ok.

accept_loop(LSock, Tab) ->
    case gen_tcp:accept(LSock, 200) of
        {ok, Sock} ->
            spawn(fun() -> handle_conn(Sock, Tab) end),
            accept_loop(LSock, Tab);
        {error, timeout} ->
            accept_loop(LSock, Tab);
        {error, closed} ->
            ok
    end.

handle_conn(Sock, Tab) ->
    try
        case gen_tcp:recv(Sock, 0, 5000) of
            {ok, {http_request, Method, {abs_path, RawPath}, _Vsn}} ->
                Hdrs = read_headers(Sock, #{}),
                CL = workerd_rpc_config:to_integer(maps:get(<<"content-length">>, Hdrs, <<"0">>), 0),
                ok = inet:setopts(Sock, [{packet, raw}]),
                Body = read_exact(Sock, CL),
                MethodBin = normalize_method(Method),
                PathBin = strip_query(RawPath),
                ets:insert(Tab, {last_method, MethodBin}),
                ets:insert(Tab, {last_path, PathBin}),
                ets:insert(Tab, {last_auth, maps:get(<<"authorization">>, Hdrs, <<>>)}),
                {Status, RespMap} = route_mock(MethodBin, PathBin, Body, Tab),
                RespJson = workerd_rpc_config:json_encode(RespMap),
                Reply = [
                    "HTTP/1.1 ", integer_to_list(Status), " OK\r\n",
                    "Content-Type: application/json\r\n",
                    "Content-Length: ", integer_to_list(byte_size(RespJson)), "\r\n",
                    "Connection: close\r\n\r\n",
                    RespJson
                ],
                _ = gen_tcp:send(Sock, Reply);
            _ ->
                ok
        end
    after
        gen_tcp:close(Sock)
    end.

read_headers(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, http_eoh} -> Acc;
        {ok, {http_header, _, Name, _, Val}} ->
            Key = string:lowercase(workerd_rpc_config:to_binary(Name)),
            read_headers(Sock, Acc#{Key => workerd_rpc_config:to_binary(Val)});
        _ -> Acc
    end.

read_exact(_Sock, 0) -> <<>>;
read_exact(Sock, N) ->
    {ok, Bin} = gen_tcp:recv(Sock, N, 5000),
    Bin.

route_mock(<<"POST">>, <<"/video/v1/assets">>, Body, Tab) ->
    Payload = decode_map(Body),
    Id = next_id(Tab, <<"mux-asset">>),
    Asset = #{
        <<"id">> => Id,
        <<"status">> => <<"ready">>,
        <<"duration">> => 42.5,
        <<"playback_ids">> => [#{<<"id">> => <<"pb-", Id/binary>>, <<"policy">> => <<"public">>}],
        <<"meta">> => maps:get(<<"meta">>, Payload, #{}),
        <<"passthrough">> => maps:get(<<"passthrough">>, Payload, <<>>)
    },
    ets:insert(Tab, {{asset, Id}, Asset}),
    {201, #{<<"data">> => Asset}};

route_mock(<<"GET">>, <<"/video/v1/assets">>, _Body, Tab) ->
    Assets = [V || {{asset, _}, V} <- ets:tab2list(Tab)],
    {200, #{<<"data">> => Assets}};

route_mock(<<"GET">>, <<"/video/v1/assets/", Id/binary>>, _Body, Tab) ->
    case ets:lookup(Tab, {asset, Id}) of
        [{_, Asset}] -> {200, #{<<"data">> => Asset}};
        [] -> {404, #{<<"error">> => #{<<"message">> => <<"Asset not found">>}}}
    end;

route_mock(<<"PATCH">>, <<"/video/v1/assets/", Id/binary>>, Body, Tab) ->
    Payload = decode_map(Body),
    case ets:lookup(Tab, {asset, Id}) of
        [{_, Asset}] ->
            Updated = Asset#{<<"meta">> => maps:get(<<"meta">>, Payload, maps:get(<<"meta">>, Asset, #{}))},
            ets:insert(Tab, {{asset, Id}, Updated}),
            {200, #{<<"data">> => Updated}};
        [] ->
            {404, #{<<"error">> => #{<<"message">> => <<"Asset not found">>}}}
    end;

route_mock(<<"DELETE">>, <<"/video/v1/assets/", Id/binary>>, _Body, Tab) ->
    ets:delete(Tab, {asset, Id}),
    {204, #{}};

route_mock(<<"POST">>, <<"/video/v1/uploads">>, _Body, Tab) ->
    Id = next_id(Tab, <<"mux-up">>),
    {201, #{<<"data">> => #{
        <<"id">> => Id,
        <<"url">> => <<"https://direct-upload.mux.test/upload/", Id/binary>>,
        <<"status">> => <<"waiting">>
    }}};

route_mock(<<"POST">>, <<"/video/v1/live-streams">>, Body, Tab) ->
    Payload = decode_map(Body),
    Id = next_id(Tab, <<"mux-live">>),
    Live = #{
        <<"id">> => Id,
        <<"status">> => <<"idle">>,
        <<"stream_key">> => <<"sk-", Id/binary>>,
        <<"playback_ids">> => [#{<<"id">> => <<"lpb-", Id/binary>>, <<"policy">> => <<"public">>}],
        <<"meta">> => maps:get(<<"meta">>, Payload, #{})
    },
    ets:insert(Tab, {{live, Id}, Live}),
    {201, #{<<"data">> => Live}};

route_mock(<<"GET">>, <<"/video/v1/live-streams">>, _Body, Tab) ->
    Lives = [V || {{live, _}, V} <- ets:tab2list(Tab)],
    {200, #{<<"data">> => Lives}};

route_mock(<<"GET">>, <<"/video/v1/live-streams/", Id/binary>>, _Body, Tab) ->
    case ets:lookup(Tab, {live, Id}) of
        [{_, Live}] -> {200, #{<<"data">> => Live}};
        [] -> {404, #{<<"error">> => #{<<"message">> => <<"Live stream not found">>}}}
    end;

route_mock(<<"DELETE">>, <<"/video/v1/live-streams/", Id/binary>>, _Body, Tab) ->
    ets:delete(Tab, {live, Id}),
    {204, #{}};

route_mock(<<"POST">>, <<"/video/v1/watermarks">>, Body, Tab) ->
    Payload = decode_map(Body),
    Id = next_id(Tab, <<"wm">>),
    Wm = Payload#{<<"uid">> => Id},
    ets:insert(Tab, {{wm, Id}, Wm}),
    {201, #{<<"data">> => Wm}};

route_mock(<<"GET">>, <<"/video/v1/watermarks">>, _Body, Tab) ->
    Wms = [V || {{wm, _}, V} <- ets:tab2list(Tab)],
    {200, #{<<"data">> => Wms}};

route_mock(<<"DELETE">>, <<"/video/v1/watermarks/", Id/binary>>, _Body, Tab) ->
    ets:delete(Tab, {wm, Id}),
    {200, #{<<"deleted">> => true}};

%% Mux playback-ids creation (signed playback token)
route_mock(<<"POST">>, Path, _Body, Tab) ->
    case binary:split(Path, <<"/">>, [global, trim_all]) of
        [<<"video">>, <<"v1">>, <<"assets">>, Id, <<"playback-ids">>] ->
            case ets:lookup(Tab, {asset, Id}) of
                [{_, _}] ->
                    {201, #{<<"data">> => #{<<"id">> => <<"signed-pb-", Id/binary>>, <<"policy">> => <<"signed">>}}};
                [] ->
                    {404, #{<<"error">> => #{<<"message">> => <<"Asset not found">>}}}
            end;
        [<<"v3">>, <<"config">>, <<"paths">>, <<"add">>, Name] ->
            {200, #{<<"name">> => Name, <<"status">> => <<"ready">>}};
        [<<"asset">>, <<"import">>] ->
            Id = next_id(Tab, <<"lp-asset">>),
            {201, #{<<"id">> => Id, <<"playbackId">> => <<"lpb-", Id/binary>>, <<"status">> => <<"ready">>}};
        [<<"stream">>, <<"direct_upload">>] ->
            Id = next_id(Tab, <<"hls-up">>),
            {200, #{<<"result">> => #{<<"uid">> => Id, <<"uploadURL">> => <<"https://hls-origin.test/upload/", Id/binary>>}}};
        _ ->
            {404, #{<<"error">> => #{<<"message">> => <<"Unhandled mock path: ", Path/binary>>}}}
    end;

route_mock(_Method, Path, _Body, _Tab) ->
    {404, #{<<"error">> => #{<<"message">> => <<"Unhandled mock path: ", Path/binary>>}}}.

next_id(Tab, Prefix) ->
    N = ets:update_counter(Tab, seq, {2, 1}, {seq, 0}),
    <<Prefix/binary, "-", (integer_to_binary(N))/binary>>.

decode_map(<<>>) -> #{};
decode_map(Bin) ->
    case workerd_rpc_config:json_decode(Bin) of
        {ok, M} when is_map(M) -> M;
        _ -> #{}
    end.

normalize_method(M) when is_atom(M) -> string:uppercase(atom_to_binary(M, utf8));
normalize_method(M) -> string:uppercase(workerd_rpc_config:to_binary(M)).

strip_query(RawPath) ->
    Bin = workerd_rpc_config:to_binary(RawPath),
    case binary:split(Bin, <<"?">>) of
        [P | _] -> P;
        [] -> Bin
    end.

%%%===================================================================
%%% Test Helpers
%%%===================================================================

clear_stream_env() ->
    lists:foreach(
        fun(K) -> _ = os:unsetenv(K) end,
        [
            "BINDING_STREAM_ENDPOINT",
            "BINDING_STREAM_API_KEY",
            "BINDING_STREAM_API_SECRET",
            "BINDING_STREAM_PROVIDER",
            "BINDING_STREAM_SIGNING_KEY",
            "BINDING_STREAM_TIMEOUT_MS",
            "BINDING_STREAM_ENABLED",
            "BINDINGS_CONFIG_JSON"
        ]
    ),
    ok.

http_json(Method, Port, Path, Body) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    {ok, {{_, Status, _}, _, RespBody}} =
        httpc:request(Method, {Url, [], "application/json", Body}, [{timeout, 5000}], [{body_format, binary}]),
    {ok, Decoded} = workerd_rpc_config:json_decode(RespBody),
    {Status, Decoded}.
