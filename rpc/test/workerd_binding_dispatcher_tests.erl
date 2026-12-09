-module(workerd_binding_dispatcher_tests).
-include_lib("eunit/include/eunit.hrl").

%%%===================================================================
%%% EUnit Suite for workerd_binding_dispatcher (Workers for Platforms)
%%%===================================================================

dispatcher_test_() ->
    {setup,
     fun() ->
         _ = application:load(workerd_rpc),
         application:set_env(workerd_rpc, tcp_port, 0),
         application:set_env(workerd_rpc, http_port, 0),
         application:set_env(workerd_rpc, auth_token, <<>>),
         {ok, _} = application:ensure_all_started(workerd_rpc),
         {ok, _} = workerd_native_bindings:refresh(),
         #{
             tcp_port => workerd_rpc_tcp:port(),
             http_port => workerd_rpc_http:port()
         }
     end,
     fun(_Ctx) ->
         clear_dispatcher_env(),
         application:stop(workerd_rpc)
     end,
     fun(Ctx) ->
         [
             {"Plugin auto-discovery, catalog metadata & native runtime flags",
              fun() -> test_autodiscovery_and_metadata(Ctx) end},
             {"Script registration CRUD, tag/namespace filtering, stats & validation",
              fun() -> test_script_registry_crud(Ctx) end},
             {"RPC dispatch proxies HTTP requests with WFP context headers & binary bodies",
              fun() -> test_rpc_dispatch_proxy(Ctx) end},
             {"Raw HTTP proxy preserves paths, query, headers, redirects & distinguishes 404s",
              fun() -> test_raw_http_proxy(Ctx) end},
             {"Fallback resolution via workerd_rpc_registry routes (prefixed, direct & worker ref)",
              fun() -> test_registry_fallback_resolution(Ctx) end},
             {"Feature gating via BINDING_DISPATCHER_ENABLED=false returns HTTP 403",
              fun() -> test_feature_gating(Ctx) end}
         ]
     end}.

%%%===================================================================
%%% 1. Auto-Discovery & Metadata
%%%===================================================================

test_autodiscovery_and_metadata(_Ctx) ->
    clear_dispatcher_env(),
    Info = workerd_binding_dispatcher:info(),
    ?assertEqual(<<"dispatcher">>, maps:get(key, Info)),
    ?assertEqual([<<"dispatch_namespace">>], maps:get(wrangler_types, Info)),
    ?assertEqual(false, maps:get(requires_downstream, Info)),
    ?assertEqual(true, maps:get(downstream_configured, Info)),
    ?assertEqual(true, maps:get(default_enabled, Info)),

    {ok, ByKey} = workerd_native_bindings:get_binding(<<"dispatcher">>),
    ?assertEqual(true, maps:get(<<"implemented">>, ByKey)),
    ?assertEqual(true, maps:get(<<"enabled">>, ByKey)),
    ?assertEqual(false, maps:get(<<"requires_downstream">>, ByKey)),
    ?assertEqual(true, maps:get(<<"downstream_configured">>, ByKey)),
    ?assertEqual(<<"dispatch_namespace">>, maps:get(<<"wrangler_type">>, ByKey)),
    ?assertEqual(<<"bindings.dispatcher.enabled">>, maps:get(<<"helm_flag">>, ByKey)),

    %% Lookup by Wrangler type also resolves cleanly
    {ok, ByType} = workerd_native_bindings:get_binding(<<"dispatch_namespace">>),
    ?assertEqual(<<"dispatcher">>, maps:get(<<"key">>, ByType)).

%%%===================================================================
%%% 2. Script Registration CRUD & Validation
%%%===================================================================

test_script_registry_crud(#{http_port := Port}) ->
    %% Validation errors
    {400, BadNoScript} = http_json(post, Port, "/rpc/v1/native/dispatcher/register_script", #{
        <<"namespace">> => <<"prod-customers">>,
        <<"service_url">> => <<"http://127.0.0.1:9999">>
    }),
    ?assertEqual(false, maps:get(<<"ok">>, BadNoScript)),
    ?assertEqual(<<"invalid_params">>, maps:get(<<"code">>, maps:get(<<"error">>, BadNoScript))),

    {400, BadNoTarget} = http_json(post, Port, "/rpc/v1/native/dispatcher/register_script", #{
        <<"namespace">> => <<"prod-customers">>,
        <<"script">> => <<"tenant-empty">>
    }),
    ?assertEqual(<<"invalid_params">>, maps:get(<<"code">>, maps:get(<<"error">>, BadNoTarget))),

    {400, BadScheme} = http_json(post, Port, "/rpc/v1/native/dispatcher/register_script", #{
        <<"namespace">> => <<"prod-customers">>,
        <<"script">> => <<"tenant-bad">>,
        <<"service_url">> => <<"ftp://invalid.local">>
    }),
    ?assertEqual(<<"invalid_params">>, maps:get(<<"code">>, maps:get(<<"error">>, BadScheme))),

    %% Register two scripts across two namespaces
    {200, Reg1} = http_json(post, Port, "/rpc/v1/native/dispatcher/register_script", #{
        <<"namespace">> => <<"prod-customers">>,
        <<"script">> => <<"acme-shop">>,
        <<"service_url">> => <<"http://worker-acme-shop.default.svc.cluster.local:8080">>,
        <<"tags">> => [<<"tier:enterprise">>, <<"region:us">>],
        <<"outbound">> => #{<<"service">> => <<"egress-guard">>, <<"parameters">> => [<<"tenant">>]}
    }),
    ?assertEqual(true, maps:get(<<"ok">>, Reg1)),
    ?assertEqual(true, maps:get(<<"registered">>, maps:get(<<"result">>, Reg1))),

    {200, Reg2} = http_json(post, Port, "/rpc/v1/native/dispatcher/register_script", #{
        <<"namespace">> => <<"staging-customers">>,
        <<"script">> => <<"beta-app">>,
        <<"service_url">> => <<"http://worker-beta-app.default.svc.cluster.local:8080">>,
        <<"tags">> => [<<"tier:free">>]
    }),
    ?assertEqual(true, maps:get(<<"ok">>, Reg2)),

    %% List namespaces
    {200, NsResp} = http_json(post, Port, "/rpc/v1/native/dispatcher/list_namespaces", #{}),
    NsRes = maps:get(<<"result">>, NsResp),
    ?assert(maps:get(<<"count">>, NsRes) >= 2),

    %% REST GET /rpc/v1/native/dispatcher/namespaces also works
    {200, RestNs} = http_json(get, Port, "/rpc/v1/native/dispatcher/namespaces", undefined),
    ?assertEqual(true, maps:get(<<"ok">>, RestNs)),

    %% List scripts filtered by namespace and tag
    {200, ListProd} = http_json(post, Port, "/rpc/v1/native/dispatcher/list_scripts", #{
        <<"namespace">> => <<"prod-customers">>,
        <<"tag">> => <<"tier:enterprise">>
    }),
    ProdScripts = maps:get(<<"scripts">>, maps:get(<<"result">>, ListProd)),
    ?assertEqual(1, length(ProdScripts)),
    ?assertEqual(<<"acme-shop">>, maps:get(<<"script">>, hd(ProdScripts))),

    %% Catalog resource_count reflects registered scripts
    {ok, CatEntry} = workerd_native_bindings:get_binding(<<"dispatcher">>),
    ?assert(maps:get(<<"resource_count">>, CatEntry) >= 2),

    %% Unregister scripts
    {200, Unreg1} = http_json(post, Port, "/rpc/v1/native/dispatcher/unregister_script", #{
        <<"namespace">> => <<"prod-customers">>,
        <<"script">> => <<"acme-shop">>
    }),
    ?assertEqual(true, maps:get(<<"unregistered">>, maps:get(<<"result">>, Unreg1))),

    {200, Unreg2} = http_json(post, Port, "/rpc/v1/native/dispatcher/unregister_script", #{
        <<"namespace">> => <<"staging-customers">>,
        <<"script">> => <<"beta-app">>
    }),
    ?assertEqual(true, maps:get(<<"unregistered">>, maps:get(<<"result">>, Unreg2))),

    %% Unregistering non-existent script returns unregistered=false
    {200, UnregMissing} = http_json(post, Port, "/rpc/v1/native/dispatcher/unregister_script", #{
        <<"namespace">> => <<"prod-customers">>,
        <<"script">> => <<"acme-shop">>
    }),
    ?assertEqual(false, maps:get(<<"unregistered">>, maps:get(<<"result">>, UnregMissing))).

%%%===================================================================
%%% 3. RPC Dispatch Proxy + Context Headers + Binary Response
%%%===================================================================

test_rpc_dispatch_proxy(#{http_port := Port}) ->
    {MockPid, MockPort} = start_mock_worker_server(),
    try
        MockUrl = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        {200, _} = http_json(post, Port, "/rpc/v1/native/dispatcher/register_script", #{
            <<"namespace">> => <<"wfp-ns">>,
            <<"script">> => <<"customer-echo">>,
            <<"service_url">> => MockUrl,
            <<"outbound">> => #{<<"service">> => <<"outbound-gw">>, <<"parameters">> => [<<"customer_id">>]}
        }),

        %% Dispatch POST with props, args, limits, custom headers & query
        {200, DispResp} = http_json(post, Port, "/rpc/v1/native/dispatcher/dispatch", #{
            <<"namespace">> => <<"wfp-ns">>,
            <<"script">> => <<"customer-echo">>,
            <<"method">> => <<"POST">>,
            <<"url">> => <<"https://shop.tenant.example/api/orders?dry_run=1&mode=fast">>,
            <<"headers">> => #{
                <<"content-type">> => <<"application/json">>,
                <<"x-custom-trace">> => <<"trace-777">>
            },
            <<"body">> => <<"{\"item\":\"widget\"}">>,
            <<"args">> => #{<<"customer_id">> => <<"cust-42">>},
            <<"options">> => #{
                <<"props">> => #{<<"plan">> => <<"pro">>, <<"tenantId">> => 42},
                <<"limits">> => #{<<"cpuMs">> => 50, <<"subRequests">> => 25}
            }
        }),
        ?assertEqual(true, maps:get(<<"ok">>, DispResp)),
        Res = maps:get(<<"result">>, DispResp),
        ?assertEqual(200, maps:get(<<"status">>, Res)),
        ?assertEqual(<<"utf8">>, maps:get(<<"body_encoding">>, Res)),
        ?assertEqual(<<"dispatch_table">>, maps:get(<<"resolved_via">>, Res)),

        {ok, Echoed} = workerd_rpc_config:json_decode(maps:get(<<"body">>, Res)),
        ?assertEqual(<<"POST">>, maps:get(<<"method">>, Echoed)),
        ?assertEqual(<<"/api/orders?dry_run=1&mode=fast">>, maps:get(<<"path">>, Echoed)),
        ?assertEqual(<<"{\"item\":\"widget\"}">>, maps:get(<<"body">>, Echoed)),

        EchoHdrs = maps:get(<<"headers">>, Echoed),
        ?assertEqual(<<"wfp-ns">>, maps:get(<<"x-workerd-dispatch-namespace">>, EchoHdrs)),
        ?assertEqual(<<"customer-echo">>, maps:get(<<"x-workerd-dispatch-script">>, EchoHdrs)),
        ?assertEqual(<<"trace-777">>, maps:get(<<"x-custom-trace">>, EchoHdrs)),
        ?assertEqual(<<"50">>, maps:get(<<"x-workerd-limit-cpu-ms">>, EchoHdrs)),
        ?assertEqual(<<"25">>, maps:get(<<"x-workerd-limit-subrequests">>, EchoHdrs)),
        ?assertEqual(<<"shop.tenant.example">>, maps:get(<<"x-forwarded-host">>, EchoHdrs)),
        ?assertEqual(<<"https">>, maps:get(<<"x-forwarded-proto">>, EchoHdrs)),

        %% Decode base64 JSON X-Workerd-Props & X-Workerd-Dispatch-Args
        {ok, DecProps} = workerd_rpc_config:json_decode(base64:decode(maps:get(<<"x-workerd-props">>, EchoHdrs))),
        ?assertEqual(#{<<"plan">> => <<"pro">>, <<"tenantId">> => 42}, DecProps),
        {ok, DecArgs} = workerd_rpc_config:json_decode(base64:decode(maps:get(<<"x-workerd-dispatch-args">>, EchoHdrs))),
        ?assertEqual(#{<<"customer_id">> => <<"cust-42">>}, DecArgs),
        {ok, DecOutbound} = workerd_rpc_config:json_decode(maps:get(<<"x-workerd-dispatch-outbound">>, EchoHdrs)),
        ?assertEqual(<<"outbound-gw">>, maps:get(<<"service">>, DecOutbound)),

        %% Non-UTF8 binary response is safely base64-encoded in JSON RPC response
        {200, BinResp} = http_json(post, Port, "/rpc/v1/native/dispatcher/dispatch", #{
            <<"namespace">> => <<"wfp-ns">>,
            <<"script">> => <<"customer-echo">>,
            <<"method">> => <<"GET">>,
            <<"path">> => <<"/binary">>
        }),
        BinRes = maps:get(<<"result">>, BinResp),
        ?assertEqual(200, maps:get(<<"status">>, BinRes)),
        ?assertEqual(<<"base64">>, maps:get(<<"body_encoding">>, BinRes)),
        ?assertEqual(null, maps:get(<<"body">>, BinRes)),
        ?assertEqual(<<16#89, $P, $N, $G, 16#FF, 16#FE, 0, 1>>, base64:decode(maps:get(<<"body_base64">>, BinRes))),

        %% Missing script returns script_not_found error
        {400, MissingResp} = http_json(post, Port, "/rpc/v1/native/dispatcher/dispatch", #{
            <<"namespace">> => <<"wfp-ns">>,
            <<"script">> => <<"does-not-exist">>
        }),
        ?assertEqual(false, maps:get(<<"ok">>, MissingResp)),
        ?assertEqual(<<"script_not_found">>, maps:get(<<"code">>, maps:get(<<"error">>, MissingResp)))
    after
        _ = http_json(post, Port, "/rpc/v1/native/dispatcher/unregister_script", #{
            <<"namespace">> => <<"wfp-ns">>,
            <<"script">> => <<"customer-echo">>
        }),
        MockPid ! stop
    end.

%%%===================================================================
%%% 4. Raw HTTP Proxy (/rpc/v1/native/dispatcher/proxy/:ns/:script/*)
%%%===================================================================

test_raw_http_proxy(#{http_port := Port}) ->
    {MockPid, MockPort} = start_mock_worker_server(),
    try
        MockUrl = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        {200, _} = http_json(post, Port, "/rpc/v1/native/dispatcher/register_script", #{
            <<"namespace">> => <<"raw-ns">>,
            <<"script">> => <<"raw-worker">>,
            <<"service_url">> => MockUrl
        }),

        %% 1. Raw POST mirroring exact JS shim request with target URL & base64 props
        PropsB64 = binary_to_list(base64:encode(<<"{\"role\":\"admin\"}">>)),
        {200, RawHdrs, RawBody} = http_req(
            post,
            Port,
            "/rpc/v1/native/dispatcher/proxy/raw-ns/raw-worker/items/123?tag=a&tag=b",
            [
                {"content-type", "text/plain"},
                {"x-workerd-dispatch-target-url", "https://tenant.app/items/123?tag=a&tag=b"},
                {"x-workerd-props", PropsB64},
                {"x-workerd-limit-cpu-ms", "30"}
            ],
            <<"hello-raw-body">>
        ),
        ?assertEqual(undefined, proplists:get_value("x-workerd-dispatch-error", RawHdrs)),
        {ok, Dec} = workerd_rpc_config:json_decode(RawBody),
        ?assertEqual(<<"POST">>, maps:get(<<"method">>, Dec)),
        ?assertEqual(<<"/items/123?tag=a&tag=b">>, maps:get(<<"path">>, Dec)),
        ?assertEqual(<<"hello-raw-body">>, maps:get(<<"body">>, Dec)),
        DecHdrs = maps:get(<<"headers">>, Dec),
        ?assertEqual(<<"raw-ns">>, maps:get(<<"x-workerd-dispatch-namespace">>, DecHdrs)),
        ?assertEqual(<<"raw-worker">>, maps:get(<<"x-workerd-dispatch-script">>, DecHdrs)),
        ?assertEqual(list_to_binary(PropsB64), maps:get(<<"x-workerd-props">>, DecHdrs)),
        ?assertEqual(<<"30">>, maps:get(<<"x-workerd-limit-cpu-ms">>, DecHdrs)),
        %% Internal target URL header must NOT leak to user worker
        ?assertEqual(false, maps:is_key(<<"x-workerd-dispatch-target-url">>, DecHdrs)),

        %% 2. Binary response passes through raw HTTP proxy untouched
        {200, BinHdrs, BinBody} = http_req(
            get,
            Port,
            "/rpc/v1/native/dispatcher/proxy/raw-ns/raw-worker/binary",
            [],
            <<>>
        ),
        ?assertEqual("application/octet-stream", proplists:get_value("content-type", BinHdrs)),
        ?assertEqual(<<16#89, $P, $N, $G, 16#FF, 16#FE, 0, 1>>, BinBody),

        %% 3. Redirect 302 from target worker is NOT followed by httpc
        {302, RedirHdrs, _} = http_req(
            get,
            Port,
            "/rpc/v1/native/dispatcher/proxy/raw-ns/raw-worker/redirect",
            [],
            <<>>
        ),
        ?assertEqual("https://example.com/login", proplists:get_value("location", RedirHdrs)),

        %% 4. Legitimate 404 from target worker has NO x-workerd-dispatch-error header
        {404, Worker404Hdrs, Worker404Body} = http_req(
            get,
            Port,
            "/rpc/v1/native/dispatcher/proxy/raw-ns/raw-worker/worker-404",
            [],
            <<>>
        ),
        ?assertEqual(undefined, proplists:get_value("x-workerd-dispatch-error", Worker404Hdrs)),
        ?assertEqual(<<"worker-not-found">>, Worker404Body),

        %% 5. Missing script returns 404 WITH x-workerd-dispatch-error: script_not_found
        {404, MissHdrs, MissBody} = http_req(
            get,
            Port,
            "/rpc/v1/native/dispatcher/proxy/raw-ns/no-such-script/hello",
            [],
            <<>>
        ),
        ?assertEqual("script_not_found", proplists:get_value("x-workerd-dispatch-error", MissHdrs)),
        {ok, MissJson} = workerd_rpc_config:json_decode(MissBody),
        ?assertEqual(<<"script_not_found">>, maps:get(<<"code">>, maps:get(<<"error">>, MissJson)))
    after
        _ = http_json(post, Port, "/rpc/v1/native/dispatcher/unregister_script", #{
            <<"namespace">> => <<"raw-ns">>,
            <<"script">> => <<"raw-worker">>
        }),
        MockPid ! stop
    end.

%%%===================================================================
%%% 5. workerd_rpc_registry Fallback Resolution
%%%===================================================================

test_registry_fallback_resolution(#{http_port := Port}) ->
    {MockPid, MockPort} = start_mock_worker_server(),
    try
        MockUrl = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [MockPort])),

        %% A) Prefixed worker route (<dispatch_ns>--<script>) in workerd_rpc_registry
        {ok, _} = workerd_rpc_registry:route_upsert(#{
            <<"worker">> => <<"tenants--prefixed-app">>,
            <<"namespace">> => <<"default">>,
            <<"service_url">> => MockUrl,
            <<"ready">> => true
        }),
        {200, PrefResp} = http_json(post, Port, "/rpc/v1/native/dispatcher/dispatch", #{
            <<"namespace">> => <<"tenants">>,
            <<"script">> => <<"prefixed-app">>,
            <<"method">> => <<"GET">>,
            <<"path">> => <<"/from-prefixed">>
        }),
        PrefRes = maps:get(<<"result">>, PrefResp),
        ?assertEqual(200, maps:get(<<"status">>, PrefRes)),
        ?assertEqual(<<"workerd_rpc_registry">>, maps:get(<<"resolved_via">>, PrefRes)),
        {ok, PrefEcho} = workerd_rpc_config:json_decode(maps:get(<<"body">>, PrefRes)),
        ?assertEqual(<<"/from-prefixed">>, maps:get(<<"path">>, PrefEcho)),

        %% B) Direct worker name route in workerd_rpc_registry
        {ok, _} = workerd_rpc_registry:route_upsert(#{
            <<"worker">> => <<"direct-worker">>,
            <<"namespace">> => <<"default">>,
            <<"service_url">> => MockUrl,
            <<"ready">> => true
        }),
        {200, DirResp} = http_json(post, Port, "/rpc/v1/native/dispatcher/dispatch", #{
            <<"namespace">> => <<"any-ns">>,
            <<"script">> => <<"direct-worker">>,
            <<"method">> => <<"GET">>,
            <<"path">> => <<"/from-direct">>
        }),
        DirRes = maps:get(<<"result">>, DirResp),
        ?assertEqual(200, maps:get(<<"status">>, DirRes)),
        ?assertEqual(<<"workerd_rpc_registry">>, maps:get(<<"resolved_via">>, DirRes)),

        %% C) Dispatch table entry referencing a registry worker name (no inline service_url)
        {200, _} = http_json(post, Port, "/rpc/v1/native/dispatcher/register_script", #{
            <<"namespace">> => <<"alias-ns">>,
            <<"script">> => <<"friendly-alias">>,
            <<"worker">> => <<"direct-worker">>,
            <<"worker_namespace">> => <<"default">>
        }),
        {200, AliasResp} = http_json(post, Port, "/rpc/v1/native/dispatcher/dispatch", #{
            <<"namespace">> => <<"alias-ns">>,
            <<"script">> => <<"friendly-alias">>,
            <<"method">> => <<"GET">>,
            <<"path">> => <<"/from-alias">>
        }),
        AliasRes = maps:get(<<"result">>, AliasResp),
        ?assertEqual(200, maps:get(<<"status">>, AliasRes)),
        ?assertEqual(<<"dispatch_table+registry">>, maps:get(<<"resolved_via">>, AliasRes))
    after
        _ = http_json(post, Port, "/rpc/v1/native/dispatcher/unregister_script", #{
            <<"namespace">> => <<"alias-ns">>,
            <<"script">> => <<"friendly-alias">>
        }),
        ok = workerd_rpc_registry:route_delete(<<"default">>, <<"tenants--prefixed-app">>),
        ok = workerd_rpc_registry:route_delete(<<"default">>, <<"direct-worker">>),
        MockPid ! stop
    end.

%%%===================================================================
%%% 6. Feature Gating (BINDING_DISPATCHER_ENABLED=false)
%%%===================================================================

test_feature_gating(#{http_port := Port}) ->
    clear_dispatcher_env(),
    try
        true = os:putenv("BINDING_DISPATCHER_ENABLED", "false"),
        {403, RpcBlocked} = http_json(post, Port, "/rpc/v1/native/dispatcher/list_namespaces", #{}),
        ?assertEqual(false, maps:get(<<"ok">>, RpcBlocked)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, RpcBlocked))),

        {403, _Hdrs, RawBlockedBin} = http_req(
            get,
            Port,
            "/rpc/v1/native/dispatcher/proxy/ns/script/test",
            [],
            <<>>
        ),
        {ok, RawBlocked} = workerd_rpc_config:json_decode(RawBlockedBin),
        ?assertEqual(false, maps:get(<<"ok">>, RawBlocked)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, RawBlocked)))
    after
        clear_dispatcher_env()
    end.

%%%===================================================================
%%% Local Mock Target Worker HTTP Server
%%%===================================================================

start_mock_worker_server() ->
    {ok, LSock} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(LSock),
    Pid = spawn(fun() -> mock_accept_loop(LSock) end),
    ok = gen_tcp:controlling_process(LSock, Pid),
    {Pid, Port}.

mock_accept_loop(LSock) ->
    receive
        stop ->
            gen_tcp:close(LSock)
    after 0 ->
        case gen_tcp:accept(LSock, 100) of
            {ok, Sock} ->
                spawn(fun() -> mock_handle_conn(Sock) end),
                mock_accept_loop(LSock);
            {error, timeout} ->
                mock_accept_loop(LSock);
            {error, _} ->
                gen_tcp:close(LSock)
        end
    end.

mock_handle_conn(Sock) ->
    case read_mock_http(Sock, <<>>) of
        {ok, Method, Path, Headers, Body} ->
            {Status, Reason, ExtraHdrs, RespBody} = case Path of
                <<"/binary">> ->
                    {200, <<"OK">>, [{<<"Content-Type">>, <<"application/octet-stream">>}],
                     <<16#89, $P, $N, $G, 16#FF, 16#FE, 0, 1>>};
                <<"/redirect">> ->
                    {302, <<"Found">>, [
                        {<<"Location">>, <<"https://example.com/login">>},
                        {<<"Content-Type">>, <<"text/plain">>}
                    ], <<"redirecting">>};
                <<"/worker-404">> ->
                    {404, <<"Not Found">>, [{<<"Content-Type">>, <<"text/plain">>}], <<"worker-not-found">>};
                _ ->
                    Payload = workerd_rpc_config:json_encode(#{
                        <<"method">> => Method,
                        <<"path">> => Path,
                        <<"headers">> => Headers,
                        <<"body">> => Body
                    }),
                    {200, <<"OK">>, [{<<"Content-Type">>, <<"application/json">>}], Payload}
            end,
            HdrIolist = [[K, <<": ">>, V, <<"\r\n">>] || {K, V} <- ExtraHdrs],
            Resp = [
                <<"HTTP/1.1 ">>, integer_to_binary(Status), <<" ">>, Reason, <<"\r\n">>,
                HdrIolist,
                <<"Content-Length: ">>, integer_to_binary(byte_size(RespBody)), <<"\r\n">>,
                <<"Connection: close\r\n\r\n">>,
                RespBody
            ],
            _ = gen_tcp:send(Sock, Resp),
            gen_tcp:close(Sock);
        error ->
            gen_tcp:close(Sock)
    end.

read_mock_http(Sock, Acc) ->
    case binary:match(Acc, <<"\r\n\r\n">>) of
        nomatch ->
            case gen_tcp:recv(Sock, 0, 3000) of
                {ok, Data} -> read_mock_http(Sock, <<Acc/binary, Data/binary>>);
                _ -> error
            end;
        {Pos, 4} ->
            Head = binary:part(Acc, 0, Pos),
            Rest = binary:part(Acc, Pos + 4, byte_size(Acc) - Pos - 4),
            [ReqLine | HdrLines] = binary:split(Head, <<"\r\n">>, [global]),
            [Method, Path | _] = binary:split(ReqLine, <<" ">>, [global]),
            Headers = lists:foldl(
                fun(Line, M) ->
                    case binary:split(Line, <<":">>) of
                        [K, V] -> M#{string:lowercase(string:trim(K)) => string:trim(V)};
                        _ -> M
                    end
                end,
                #{},
                HdrLines
            ),
            ContentLen = workerd_rpc_config:to_integer(maps:get(<<"content-length">>, Headers, <<"0">>), 0),
            Body = read_exact_body(Sock, Rest, ContentLen),
            {ok, Method, Path, Headers, Body}
    end.

read_exact_body(_Sock, Buf, Len) when byte_size(Buf) >= Len ->
    binary:part(Buf, 0, Len);
read_exact_body(Sock, Buf, Len) ->
    case gen_tcp:recv(Sock, 0, 3000) of
        {ok, Data} -> read_exact_body(Sock, <<Buf/binary, Data/binary>>, Len);
        _ -> Buf
    end.

%%%===================================================================
%%% HTTP Test Helpers
%%%===================================================================

http_json(Method, Port, Path, BodyTerm) ->
    {Headers, BodyBin} = case BodyTerm of
        undefined -> {[], <<>>};
        _ -> {[{"content-type", "application/json"}], workerd_rpc_config:json_encode(BodyTerm)}
    end,
    {Status, _RespHdrs, RespBody} = http_req(Method, Port, Path, Headers, BodyBin),
    {ok, Dec} = workerd_rpc_config:json_decode(RespBody),
    {Status, Dec}.

http_req(Method, Port, Path, Headers, BodyBin) ->
    Url = lists:flatten(io_lib:format("http://127.0.0.1:~p~s", [Port, Path])),
    Req = case Method of
        M when M =:= get; M =:= head; M =:= delete ->
            {Url, Headers};
        _ ->
            CT = proplists:get_value("content-type", Headers, "application/octet-stream"),
            CleanHdrs = [{K, V} || {K, V} <- Headers, string:lowercase(K) =/= "content-type"],
            {Url, CleanHdrs, CT, BodyBin}
    end,
    {ok, {{_, Status, _}, RespHdrs, RespBody}} =
        httpc:request(Method, Req, [{timeout, 5000}, {autoredirect, false}], [{body_format, binary}]),
    LowerHdrs = [{string:lowercase(K), V} || {K, V} <- RespHdrs],
    {Status, LowerHdrs, RespBody}.

clear_dispatcher_env() ->
    os:unsetenv("BINDING_DISPATCHER_ENABLED"),
    os:unsetenv("BINDING_DISPATCHER_NAMESPACES_JSON"),
    os:unsetenv("BINDINGS_CONFIG_JSON"),
    ok.
