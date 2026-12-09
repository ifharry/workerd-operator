-module(workerd_binding_browser_run_tests).
-include_lib("eunit/include/eunit.hrl").

%%%===================================================================
%%% EUnit Suite for workerd_binding_browser_run
%%%   - Auto-discovery & catalog downstream metadata
%%%   - 412 downstream_not_configured when unconfigured
%%%   - 403 binding_disabled gating
%%%   - Real local HTTP mock downstream server (Browserless + CDP)
%%%===================================================================

browser_run_test_() ->
    {setup,
     fun() ->
         clear_env(),
         _ = application:load(workerd_rpc),
         application:set_env(workerd_rpc, tcp_port, 0),
         application:set_env(workerd_rpc, http_port, 0),
         application:set_env(workerd_rpc, auth_token, <<>>),
         application:set_env(workerd_rpc, federation_peers, []),
         {ok, _} = application:ensure_all_started(workerd_rpc),
         {ok, _} = workerd_native_bindings:refresh(),
         #{
             tcp_port => workerd_rpc_tcp:port(),
             http_port => workerd_rpc_http:port()
         }
     end,
     fun(_Ctx) ->
         clear_env(),
         application:stop(workerd_rpc)
     end,
     fun(Ctx) ->
         [
             {"Plugin auto-discovery & downstream catalog metadata",
              fun() -> test_autodiscovery_and_info(Ctx) end},
             {"Unconfigured downstream returns HTTP 412 downstream_not_configured",
              fun() -> test_unconfigured_returns_412(Ctx) end},
             {"Disabled binding returns HTTP 403 binding_disabled",
              fun() -> test_disabled_returns_403(Ctx) end},
             {"Real downstream HTTP proxy: screenshot, pdf, content, scrape, fetch, sessions, limits",
              fun() -> test_real_downstream_browserless(Ctx) end},
             {"CDP provider session acquisition, /json/list & /pressure fallback",
              fun() -> test_cdp_provider_and_fallbacks(Ctx) end},
             {"BINDINGS_CONFIG_JSON configuration & downstream error handling",
              fun() -> test_json_config_and_errors(Ctx) end}
         ]
     end}.

%%%===================================================================
%%% 1. Auto-Discovery & Metadata
%%%===================================================================

test_autodiscovery_and_info(_Ctx) ->
    clear_env(),
    Info = workerd_binding_browser_run:info(),
    ?assertEqual(<<"browser_run">>, maps:get(key, Info)),
    ?assertEqual([<<"browser">>], maps:get(wrangler_types, Info)),
    ?assertEqual(true, maps:get(requires_downstream, Info)),
    ?assertEqual(false, maps:get(downstream_configured, Info)),
    ?assertEqual(<<"browserless">>, maps:get(downstream_provider, Info)),
    ?assertNotEqual(<<>>, maps:get(downstream_hint, Info)),

    %% Lookup by canonical key AND by Wrangler metadata type "browser"
    {ok, ByKey} = workerd_native_bindings:get_binding(<<"browser_run">>),
    {ok, ByType} = workerd_native_bindings:get_binding(<<"browser">>),
    ?assertEqual(<<"browser_run">>, maps:get(<<"key">>, ByKey)),
    ?assertEqual(<<"browser_run">>, maps:get(<<"key">>, ByType)),
    ?assertEqual(true, maps:get(<<"implemented">>, ByKey)),
    ?assertEqual(true, maps:get(<<"requires_downstream">>, ByKey)),
    ?assertEqual(false, maps:get(<<"downstream_configured">>, ByKey)),
    ?assertEqual(<<"browserless">>, maps:get(<<"downstream_provider">>, ByKey)),
    ?assertNotEqual(<<>>, maps:get(<<"downstream_hint">>, ByKey)).

%%%===================================================================
%%% 2. Unconfigured Downstream Guard (HTTP 412)
%%%===================================================================

test_unconfigured_returns_412(#{http_port := HttpPort, tcp_port := TcpPort}) ->
    clear_env(),
    Ops = [
        {"/rpc/v1/native/browser_run/screenshot", #{<<"url">> => <<"https://example.com">>}},
        {"/rpc/v1/native/browser_run/pdf", #{<<"url">> => <<"https://example.com">>}},
        {"/rpc/v1/native/browser_run/content", #{<<"url">> => <<"https://example.com">>}},
        {"/rpc/v1/native/browser_run/scrape", #{<<"url">> => <<"https://example.com">>}},
        {"/rpc/v1/native/browser_run/quick_action", #{<<"action">> => <<"screenshot">>, <<"options">> => #{<<"url">> => <<"https://example.com">>}}},
        {"/rpc/v1/native/browser_run/fetch", #{<<"url">> => <<"/json/version">>}},
        {"/rpc/v1/native/browser_run/acquire_session", #{}},
        {"/rpc/v1/native/browser_run/sessions", #{}},
        {"/rpc/v1/native/browser_run/limits", #{}}
    ],
    lists:foreach(
        fun({Path, Body}) ->
            {Status, Resp} = http_json(post, HttpPort, Path, Body),
            ?assertEqual(412, Status),
            ?assertEqual(false, maps:get(<<"ok">>, Resp)),
            Err = maps:get(<<"error">>, Resp),
            ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, Err)),
            Msg = maps:get(<<"message">>, Err),
            ?assertNotEqual(nomatch, binary:match(Msg, <<"BINDING_BROWSER_RUN_ENDPOINT">>))
        end,
        Ops
    ),

    %% Custom handle_http GET endpoints also return 412 when unconfigured
    lists:foreach(
        fun(Path) ->
            {Status, Resp} = http_json(get, HttpPort, Path, undefined),
            ?assertEqual(412, Status),
            ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, Resp)))
        end,
        [
            "/rpc/v1/native/browser_run/sessions",
            "/rpc/v1/native/browser_run/limits",
            "/rpc/v1/native/browser_run/fetch/json/version"
        ]
    ),

    %% TCP RPC also returns downstream_not_configured
    TcpResp = tcp_rpc(TcpPort, <<"binding.native_call">>, #{
        <<"key">> => <<"browser_run">>,
        <<"op">> => <<"screenshot">>,
        <<"payload">> => #{<<"url">> => <<"https://example.com">>}
    }),
    ?assertEqual(false, maps:get(<<"ok">>, TcpResp)),
    ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, TcpResp))).

%%%===================================================================
%%% 3. Disabled Binding Guard (HTTP 403)
%%%===================================================================

test_disabled_returns_403(#{http_port := HttpPort}) ->
    clear_env(),
    try
        true = os:putenv("BINDING_BROWSER_RUN_ENDPOINT", "http://127.0.0.1:9999"),
        true = os:putenv("BINDING_BROWSER_RUN_ENABLED", "false"),
        {403, Resp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/screenshot", #{
            <<"url">> => <<"https://example.com">>
        }),
        ?assertEqual(false, maps:get(<<"ok">>, Resp)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, Resp)))
    after
        clear_env()
    end.

%%%===================================================================
%%% 4. Real Downstream HTTP Server (Browserless Mode)
%%%===================================================================

test_real_downstream_browserless(#{http_port := HttpPort}) ->
    clear_env(),
    ExpectedToken = <<"br-secret-tok-42">>,
    FakePng = <<137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3, 4>>,
    FakePdf = <<"%PDF-1.7\n1 0 obj\n<<>>\nendobj\n%%EOF">>,
    FakeHtml = <<"<!doctype html><html><body><h1>Example</h1></body></html>">>,
    Self = self(),

    Handler = fun(Req) ->
        Self ! {mock_req, Req},
        #{method := Method, path := Path, query := Query, headers := Hdrs, body := Body} = Req,
        AuthHdr = maps:get(<<"authorization">>, Hdrs, <<>>),
        case AuthHdr =:= <<"Bearer ", ExpectedToken/binary>> of
            false ->
                {401, [{<<"Content-Type">>, <<"application/json">>}],
                 <<"{\"error\":\"missing_or_bad_bearer_token\"}">>};
            true ->
                case {Method, Path} of
                    {<<"POST">>, <<"/screenshot">>} ->
                        ?assertNotEqual(nomatch, binary:match(Query, <<"token=br-secret-tok-42">>)),
                        {ok, Dec} = workerd_rpc_config:json_decode(Body),
                        ?assertEqual(<<"https://example.com">>, maps:get(<<"url">>, Dec)),
                        {200, [{<<"Content-Type">>, <<"image/png">>}], FakePng};
                    {<<"POST">>, <<"/pdf">>} ->
                        {200, [{<<"Content-Type">>, <<"application/pdf">>}], FakePdf};
                    {<<"POST">>, <<"/content">>} ->
                        {200, [{<<"Content-Type">>, <<"text/html; charset=utf-8">>}], FakeHtml};
                    {<<"POST">>, <<"/scrape">>} ->
                        {200, [{<<"Content-Type">>, <<"application/json">>}],
                         workerd_rpc_config:json_encode(#{
                             <<"data">> => [#{<<"selector">> => <<"h1">>, <<"results">> => [#{<<"text">> => <<"Example">>}]}]
                         })};
                    {<<"POST">>, <<"/markdown">>} ->
                        {200, [{<<"Content-Type">>, <<"text/markdown">>}], <<"# Example\n">>};
                    {<<"POST">>, <<"/links">>} ->
                        {200, [{<<"Content-Type">>, <<"application/json">>}],
                         workerd_rpc_config:json_encode([<<"https://example.com/about">>])};
                    {<<"POST">>, <<"/sessions">>} ->
                        {200, [{<<"Content-Type">>, <<"application/json">>}],
                         workerd_rpc_config:json_encode(#{
                             <<"sessionId">> => <<"sess-abc-123">>,
                             <<"wsEndpoint">> => <<"ws://127.0.0.1:3000/devtools/browser/sess-abc-123">>
                         })};
                    {<<"GET">>, <<"/sessions">>} ->
                        {200, [{<<"Content-Type">>, <<"application/json">>}],
                         workerd_rpc_config:json_encode(#{
                             <<"sessions">> => [#{<<"sessionId">> => <<"sess-abc-123">>, <<"status">> => <<"active">>}]
                         })};
                    {<<"GET">>, <<"/limits">>} ->
                        {200, [{<<"Content-Type">>, <<"application/json">>}],
                         workerd_rpc_config:json_encode(#{
                             <<"maxConcurrentSessions">> => 10,
                             <<"activeSessions">> => 1
                         })};
                    {<<"POST">>, <<"/v1/custom">>} ->
                        CustomHdr = maps:get(<<"x-custom-test">>, Hdrs, <<>>),
                        {201, [{<<"Content-Type">>, <<"application/json">>}, {<<"X-Upstream-Echo">>, CustomHdr}],
                         workerd_rpc_config:json_encode(#{
                             <<"echo_body">> => Body,
                             <<"echo_query">> => Query,
                             <<"echo_hdr">> => CustomHdr
                         })};
                    {<<"GET">>, <<"/json/version">>} ->
                        {200, [{<<"Content-Type">>, <<"application/json">>}],
                         workerd_rpc_config:json_encode(#{<<"Browser">> => <<"HeadlessChrome/131.0">>})};
                    _ ->
                        {404, [{<<"Content-Type">>, <<"application/json">>}], <<"{\"error\":\"not_found\"}">>}
                end
        end
    end,

    {MockPid, MockPort} = start_mock_http(Handler),
    try
        Endpoint = lists:flatten(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        true = os:putenv("BINDING_BROWSER_RUN_ENDPOINT", Endpoint),
        true = os:putenv("BINDING_BROWSER_RUN_TOKEN", binary_to_list(ExpectedToken)),
        true = os:putenv("BINDING_BROWSER_RUN_PROVIDER", "browserless"),

        %% Live catalog now reflects downstream_configured=true
        {ok, Entry} = workerd_native_bindings:get_binding(<<"browser_run">>),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, Entry)),
        ?assertEqual(<<"browserless">>, maps:get(<<"downstream_provider">>, Entry)),

        %% 1. screenshot (direct op)
        {200, ShotResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/screenshot", #{
            <<"url">> => <<"https://example.com">>,
            <<"options">> => #{<<"fullPage">> => true}
        }),
        ?assertEqual(true, maps:get(<<"ok">>, ShotResp)),
        ShotRes = maps:get(<<"result">>, ShotResp),
        ?assertEqual(<<"screenshot">>, maps:get(<<"action">>, ShotRes)),
        ?assertEqual(<<"image/png">>, maps:get(<<"content_type">>, ShotRes)),
        ?assertEqual(<<"base64">>, maps:get(<<"encoding">>, ShotRes)),
        ?assertEqual(FakePng, base64:decode(maps:get(<<"data_base64">>, ShotRes))),
        ?assertEqual(byte_size(FakePng), maps:get(<<"byte_length">>, ShotRes)),

        %% 2. quick_action(pdf)
        {200, PdfResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/quick_action", #{
            <<"action">> => <<"pdf">>,
            <<"options">> => #{<<"url">> => <<"https://example.com">>}
        }),
        PdfRes = maps:get(<<"result">>, PdfResp),
        ?assertEqual(<<"application/pdf">>, maps:get(<<"content_type">>, PdfRes)),
        ?assertEqual(FakePdf, base64:decode(maps:get(<<"data_base64">>, PdfRes))),

        %% 3. content
        {200, ContentResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/content", #{
            <<"url">> => <<"https://example.com">>
        }),
        ContentRes = maps:get(<<"result">>, ContentResp),
        ?assertEqual(FakeHtml, maps:get(<<"content">>, ContentRes)),
        ?assertEqual(<<"utf8">>, maps:get(<<"encoding">>, ContentRes)),

        %% 4. scrape (JSON)
        {200, ScrapeResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/scrape", #{
            <<"url">> => <<"https://example.com">>,
            <<"elements">> => [#{<<"selector">> => <<"h1">>}]
        }),
        ScrapeRes = maps:get(<<"result">>, ScrapeResp),
        ?assertEqual(<<"json">>, maps:get(<<"encoding">>, ScrapeRes)),
        ?assert(is_map(maps:get(<<"data">>, ScrapeRes))),

        %% 5. markdown & links
        {200, MdResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/markdown", #{
            <<"url">> => <<"https://example.com">>
        }),
        ?assertEqual(<<"# Example\n">>, maps:get(<<"content">>, maps:get(<<"result">>, MdResp))),

        {200, LinksResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/links", #{
            <<"url">> => <<"https://example.com">>
        }),
        ?assertEqual([<<"https://example.com/about">>], maps:get(<<"data">>, maps:get(<<"result">>, LinksResp))),

        %% 6. acquire_session
        {200, AcqResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/acquire_session", #{
            <<"keep_alive">> => 60000
        }),
        AcqRes = maps:get(<<"result">>, AcqResp),
        ?assertEqual(<<"sess-abc-123">>, maps:get(<<"sessionId">>, AcqRes)),
        ?assertEqual(<<"ws://127.0.0.1:3000/devtools/browser/sess-abc-123">>, maps:get(<<"wsEndpoint">>, AcqRes)),
        ?assertEqual(<<"browserless">>, maps:get(<<"provider">>, AcqRes)),

        %% 7. sessions (POST RPC & GET HTTP)
        {200, SessResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/sessions", #{}),
        ?assertEqual(1, maps:get(<<"count">>, maps:get(<<"result">>, SessResp))),
        {200, SessGetResp} = http_json(get, HttpPort, "/rpc/v1/native/browser_run/sessions", undefined),
        ?assertEqual(1, maps:get(<<"count">>, maps:get(<<"result">>, SessGetResp))),

        %% 8. limits (POST RPC & GET HTTP)
        {200, LimResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/limits", #{}),
        ?assertEqual(10, maps:get(<<"maxConcurrentSessions">>, maps:get(<<"result">>, LimResp))),
        {200, LimGetResp} = http_json(get, HttpPort, "/rpc/v1/native/browser_run/limits", undefined),
        ?assertEqual(10, maps:get(<<"maxConcurrentSessions">>, maps:get(<<"result">>, LimGetResp))),

        %% 9. fetch RPC with full fake URL + custom headers + POST body
        {200, FetchResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/fetch", #{
            <<"url">> => <<"http://fake.host/v1/custom?mode=fast">>,
            <<"method">> => <<"POST">>,
            <<"headers">> => #{
                <<"content-type">> => <<"application/json">>,
                <<"x-custom-test">> => <<"hello-cdp">>
            },
            <<"body">> => <<"{\"hello\":\"world\"}">>
        }),
        FetchRes = maps:get(<<"result">>, FetchResp),
        ?assertEqual(201, maps:get(<<"status">>, FetchRes)),
        ?assertEqual(<<"hello-cdp">>, maps:get(<<"x-upstream-echo">>, maps:get(<<"headers">>, FetchRes))),
        {ok, Echoed} = workerd_rpc_config:json_decode(maps:get(<<"body">>, FetchRes)),
        ?assertEqual(<<"{\"hello\":\"world\"}">>, maps:get(<<"echo_body">>, Echoed)),
        ?assertEqual(<<"hello-cdp">>, maps:get(<<"echo_hdr">>, Echoed)),
        ?assertNotEqual(nomatch, binary:match(maps:get(<<"echo_query">>, Echoed), <<"mode=fast">>)),

        %% 10. Direct HTTP /fetch/* pass-through
        {200, DirectFetch} = http_json(get, HttpPort, "/rpc/v1/native/browser_run/fetch/json/version", undefined),
        ?assertEqual(<<"HeadlessChrome/131.0">>, maps:get(<<"Browser">>, DirectFetch)),

        %% Stats recorded sessions_acquired >= 1
        Stats = workerd_binding_browser_run:stats(),
        ?assert(maps:get(<<"resource_count">>, Stats) >= 1),
        ?assert(maps:get(<<"requests">>, Stats) >= 10)
    after
        stop_mock_http(MockPid),
        clear_env()
    end.

%%%===================================================================
%%% 5. CDP Provider & Browserless /pressure Fallback
%%%===================================================================

test_cdp_provider_and_fallbacks(#{http_port := HttpPort}) ->
    clear_env(),
    Handler = fun(#{method := Method, path := Path, query := Query, headers := Hdrs}) ->
        ?assertEqual(<<"Bearer cdp-tok">>, maps:get(<<"authorization">>, Hdrs, <<>>)),
        %% CDP provider must NOT inject ?token= into query string
        ?assertEqual(nomatch, binary:match(Query, <<"token=">>)),
        case {Method, Path} of
            {<<"GET">>, <<"/json/version">>} ->
                {200, [{<<"Content-Type">>, <<"application/json">>}],
                 workerd_rpc_config:json_encode(#{
                     <<"Browser">> => <<"Chrome/132.0">>,
                     <<"webSocketDebuggerUrl">> => <<"ws://127.0.0.1:9222/devtools/browser/cdp-uuid-1">>
                 })};
            {<<"GET">>, <<"/json/list">>} ->
                {200, [{<<"Content-Type">>, <<"application/json">>}],
                 workerd_rpc_config:json_encode([
                     #{<<"id">> => <<"tab-1">>, <<"type">> => <<"page">>, <<"url">> => <<"https://example.com">>}
                 ])};
            {<<"GET">>, <<"/limits">>} ->
                {404, [{<<"Content-Type">>, <<"application/json">>}], <<"{\"error\":\"not_found\"}">>};
            {<<"GET">>, <<"/pressure">>} ->
                {200, [{<<"Content-Type">>, <<"application/json">>}],
                 workerd_rpc_config:json_encode(#{<<"pressure">> => #{<<"isAvailable">> => true, <<"running">> => 2, <<"maxConcurrent">> => 8}})};
            _ ->
                {404, [{<<"Content-Type">>, <<"application/json">>}], <<"{}">>}
        end
    end,

    {MockPid, MockPort} = start_mock_http(Handler),
    try
        Endpoint = lists:flatten(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        true = os:putenv("BINDING_BROWSER_RUN_ENDPOINT", Endpoint),
        true = os:putenv("BINDING_BROWSER_RUN_TOKEN", "cdp-tok"),
        true = os:putenv("BINDING_BROWSER_RUN_PROVIDER", "cdp"),

        %% acquire_session uses /json/version on CDP
        {200, AcqResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/acquire_session", #{}),
        AcqRes = maps:get(<<"result">>, AcqResp),
        ?assertEqual(<<"cdp">>, maps:get(<<"provider">>, AcqRes)),
        ?assertEqual(<<"ws://127.0.0.1:9222/devtools/browser/cdp-uuid-1">>, maps:get(<<"wsEndpoint">>, AcqRes)),

        %% sessions uses /json/list on CDP
        {200, SessResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/sessions", #{}),
        ?assertEqual(1, maps:get(<<"count">>, maps:get(<<"result">>, SessResp))),

        %% limits falls back from 404 /limits -> 200 /pressure
        {200, LimResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/limits", #{}),
        LimRes = maps:get(<<"result">>, LimResp),
        ?assertEqual(true, maps:get(<<"isAvailable">>, maps:get(<<"pressure">>, LimRes)))
    after
        stop_mock_http(MockPid),
        clear_env()
    end.

%%%===================================================================
%%% 6. BINDINGS_CONFIG_JSON & Error Handling
%%%===================================================================

test_json_config_and_errors(#{http_port := HttpPort}) ->
    clear_env(),
    Handler = fun(#{path := Path}) ->
        case Path of
            <<"/content">> ->
                {500, [{<<"Content-Type">>, <<"text/plain">>}], <<"browser crashed">>};
            <<"/links">> ->
                {200, [{<<"Content-Type">>, <<"application/json">>}], <<"[\"https://ok.test\"]">>};
            _ ->
                {404, [{<<"Content-Type">>, <<"text/plain">>}], <<"nope">>}
        end
    end,
    {MockPid, MockPort} = start_mock_http(Handler),
    try
        CfgJson = workerd_rpc_config:json_encode(#{
            <<"browser_run">> => #{
                <<"enabled">> => true,
                <<"provider">> => <<"playwright">>,
                <<"endpoint">> => iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [MockPort])),
                <<"token">> => <<"cfg-json-tok">>
            }
        }),
        true = os:putenv("BINDINGS_CONFIG_JSON", binary_to_list(CfgJson)),

        %% Verify BINDINGS_CONFIG_JSON works without BINDING_BROWSER_RUN_ENDPOINT env var
        {ok, Entry} = workerd_native_bindings:get_binding(<<"browser_run">>),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, Entry)),
        ?assertEqual(<<"playwright">>, maps:get(<<"downstream_provider">>, Entry)),

        {200, OkResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/links", #{
            <<"url">> => <<"https://ok.test">>
        }),
        ?assertEqual([<<"https://ok.test">>], maps:get(<<"data">>, maps:get(<<"result">>, OkResp))),

        %% Downstream 500 -> downstream_error
        {400, ErrResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/content", #{
            <<"url">> => <<"https://crash.test">>
        }),
        ?assertEqual(false, maps:get(<<"ok">>, ErrResp)),
        ?assertEqual(<<"downstream_error">>, maps:get(<<"code">>, maps:get(<<"error">>, ErrResp))),

        %% Invalid quick_action -> invalid_action
        {400, BadActResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/quick_action", #{
            <<"action">> => <<"teleport">>
        }),
        ?assertEqual(<<"invalid_action">>, maps:get(<<"code">>, maps:get(<<"error">>, BadActResp))),

        %% Unsupported op -> unsupported_op
        {400, BadOpResp} = http_json(post, HttpPort, "/rpc/v1/native/browser_run/unknown_op", #{}),
        ?assertEqual(<<"unsupported_op">>, maps:get(<<"code">>, maps:get(<<"error">>, BadOpResp)))
    after
        stop_mock_http(MockPid),
        clear_env()
    end.

%%%===================================================================
%%% Test Helpers & Local Mock HTTP Server
%%%===================================================================

clear_env() ->
    _ = os:unsetenv("BINDINGS_CONFIG_JSON"),
    _ = os:unsetenv("BINDING_BROWSER_RUN_ENABLED"),
    _ = os:unsetenv("BINDING_BROWSER_RUN_ENDPOINT"),
    _ = os:unsetenv("BINDING_BROWSER_RUN_TOKEN"),
    _ = os:unsetenv("BINDING_BROWSER_RUN_PROVIDER"),
    _ = os:unsetenv("BINDING_BROWSER_RUN_TIMEOUT_MS"),
    ok.

tcp_rpc(Port, Method, Params) ->
    {ok, Sock} = gen_tcp:connect("127.0.0.1", Port, [binary, {packet, 4}, {active, false}], 3000),
    try
        Req = workerd_rpc_config:json_encode(#{
            <<"id">> => <<"br-test">>,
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

http_json(get, Port, Path, _Body) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    {ok, {{_, Status, _}, _, RespBody}} =
        httpc:request(get, {Url, []}, [{timeout, 5000}], [{body_format, binary}]),
    {ok, Decoded} = workerd_rpc_config:json_decode(RespBody),
    {Status, Decoded};
http_json(Method, Port, Path, BodyMap) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    Body = workerd_rpc_config:json_encode(BodyMap),
    {ok, {{_, Status, _}, _, RespBody}} =
        httpc:request(Method, {Url, [], "application/json", Body}, [{timeout, 5000}], [{body_format, binary}]),
    {ok, Decoded} = workerd_rpc_config:json_decode(RespBody),
    {Status, Decoded}.

start_mock_http(Handler) ->
    {ok, LSock} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(LSock),
    Pid = spawn_link(fun() -> mock_accept_loop(LSock, Handler) end),
    {Pid, Port}.

stop_mock_http(Pid) ->
    unlink(Pid),
    exit(Pid, kill),
    ok.

mock_accept_loop(LSock, Handler) ->
    case gen_tcp:accept(LSock, 500) of
        {ok, Sock} ->
            spawn(fun() -> mock_handle_conn(Sock, Handler) end),
            mock_accept_loop(LSock, Handler);
        {error, timeout} ->
            mock_accept_loop(LSock, Handler);
        {error, _} ->
            gen_tcp:close(LSock)
    end.

mock_handle_conn(Sock, Handler) ->
    try
        case read_http_req(Sock, <<>>) of
            {ok, Req} ->
                {Status, Hdrs, Body} = Handler(Req),
                Reason = status_reason(Status),
                HdrLines = [[K, <<": ">>, V, <<"\r\n">>] || {K, V} <- Hdrs],
                Resp = iolist_to_binary([
                    <<"HTTP/1.1 ">>, integer_to_binary(Status), <<" ">>, Reason, <<"\r\n">>,
                    HdrLines,
                    <<"Content-Length: ">>, integer_to_binary(byte_size(Body)), <<"\r\n">>,
                    <<"Connection: close\r\n\r\n">>,
                    Body
                ]),
                ok = gen_tcp:send(Sock, Resp);
            error ->
                ok
        end
    after
        gen_tcp:close(Sock)
    end.

read_http_req(Sock, Acc) ->
    case binary:match(Acc, <<"\r\n\r\n">>) of
        nomatch ->
            case gen_tcp:recv(Sock, 0, 3000) of
                {ok, Chunk} -> read_http_req(Sock, <<Acc/binary, Chunk/binary>>);
                _ -> error
            end;
        {Idx, 4} ->
            Head = binary:part(Acc, 0, Idx),
            Rest = binary:part(Acc, Idx + 4, byte_size(Acc) - Idx - 4),
            [ReqLine | HdrLines] = binary:split(Head, <<"\r\n">>, [global]),
            [Method, RawTarget | _] = binary:split(ReqLine, <<" ">>, [global]),
            {Path, Query} = case binary:split(RawTarget, <<"?">>) of
                [P, Q] -> {P, Q};
                [P] -> {P, <<>>}
            end,
            Hdrs = lists:foldl(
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
            ContentLen = workerd_rpc_config:to_integer(maps:get(<<"content-length">>, Hdrs, <<"0">>), 0),
            Body = read_exact_body(Sock, Rest, ContentLen),
            {ok, #{method => Method, path => Path, query => Query, headers => Hdrs, body => Body}}
    end.

read_exact_body(_Sock, Buf, Len) when byte_size(Buf) >= Len ->
    binary:part(Buf, 0, Len);
read_exact_body(Sock, Buf, Len) ->
    case gen_tcp:recv(Sock, 0, 3000) of
        {ok, Chunk} -> read_exact_body(Sock, <<Buf/binary, Chunk/binary>>, Len);
        _ -> Buf
    end.

status_reason(200) -> <<"OK">>;
status_reason(201) -> <<"Created">>;
status_reason(401) -> <<"Unauthorized">>;
status_reason(404) -> <<"Not Found">>;
status_reason(500) -> <<"Internal Server Error">>;
status_reason(_) -> <<"OK">>.
