-module(workerd_rpc_integration_tests).
-include_lib("eunit/include/eunit.hrl").

integration_test_() ->
    {setup,
     fun() ->
         _ = application:load(workerd_rpc),
         application:set_env(workerd_rpc, tcp_port, 0),
         application:set_env(workerd_rpc, http_port, 0),
         application:set_env(workerd_rpc, auth_token, <<>>),
         application:set_env(workerd_rpc, sse_keepalive_ms, 200),
         {ok, Started} = application:ensure_all_started(workerd_rpc),
         #{
             started => Started,
             tcp_port => workerd_rpc_tcp:port(),
             http_port => workerd_rpc_http:port()
         }
     end,
     fun(_Ctx) ->
         application:set_env(workerd_rpc, auth_token, <<>>),
         application:set_env(workerd_rpc, sse_keepalive_ms, 15000),
         application:stop(workerd_rpc)
     end,
     fun(Ctx) ->
         [
             {"TCP JSON-RPC protocol & persistent connection", fun() -> tcp_json_rpc_test(Ctx) end},
             {"HTTP healthz, cluster, call & binding invoke", fun() -> http_core_and_binding_test(Ctx) end},
             {"HTTP KV protocol (all paths, headers & chunked)", fun() -> http_kv_protocol_test(Ctx) end},
             {"HTTP Queue protocol (all paths & headers)", fun() -> http_queue_protocol_test(Ctx) end},
             {"HTTP Tail ingestion, history & live SSE stream", fun() -> http_tail_sse_test(Ctx) end},
             {"Real Redis RESP2 TCP provider against mock Redis", fun() -> mock_redis_provider_test(Ctx) end},
             {"HTTP service provider (RPC + raw modes) against mock HTTP", fun() -> mock_http_provider_test(Ctx) end},
             {"Auth token enforcement on TCP and HTTP", fun() -> auth_enforcement_test(Ctx) end}
         ]
     end}.

%%%===================================================================
%%% 1. TCP {packet, 4} JSON-RPC Tests
%%%===================================================================

tcp_json_rpc_test(#{tcp_port := TcpPort}) ->
    {ok, Sock} = gen_tcp:connect("127.0.0.1", TcpPort, [binary, {packet, 4}, {active, false}], 3000),
    try
        %% system.ping & alias ping
        R1 = tcp_call(Sock, <<"1">>, <<"system.ping">>, #{}),
        ?assertEqual(true, maps:get(<<"ok">>, R1)),
        ?assertEqual(true, maps:get(<<"pong">>, maps:get(<<"result">>, R1))),

        R1b = tcp_call(Sock, <<"1b">>, <<"ping">>, #{}),
        ?assertEqual(true, maps:get(<<"ok">>, R1b)),

        %% system.status & alias cluster.info
        R2 = tcp_call(Sock, <<"2">>, <<"cluster.info">>, #{}),
        ?assertEqual(true, maps:get(<<"ok">>, R2)),
        ?assert(is_list(maps:get(<<"nodes">>, maps:get(<<"result">>, R2)))),

        %% route.upsert -> route.resolve -> route.list -> route.delete
        R3 = tcp_call(Sock, <<"3">>, <<"route.upsert">>, #{
            <<"worker">> => <<"payments">>,
            <<"namespace">> => <<"prod">>,
            <<"service_url">> => <<"http://worker-payments.prod.svc:8080">>,
            <<"version_id">> => <<"ver-1">>,
            <<"ready">> => true
        }),
        ?assertEqual(true, maps:get(<<"upserted">>, maps:get(<<"result">>, R3))),

        R4 = tcp_call(Sock, <<"4">>, <<"route.resolve">>, #{<<"worker">> => <<"payments">>}),
        ?assertEqual(true, maps:get(<<"found">>, maps:get(<<"result">>, R4))),
        ?assertEqual(<<"http://worker-payments.prod.svc:8080">>,
                     maps:get(<<"service_url">>, maps:get(<<"route">>, maps:get(<<"result">>, R4)))),

        R5 = tcp_call(Sock, <<"5">>, <<"worker.list">>, #{<<"namespace">> => <<"prod">>}),
        ?assertEqual(1, length(maps:get(<<"routes">>, maps:get(<<"result">>, R5)))),

        R6 = tcp_call(Sock, <<"6">>, <<"route.delete">>, #{<<"worker">> => <<"payments">>, <<"namespace">> => <<"prod">>}),
        ?assertEqual(true, maps:get(<<"deleted">>, maps:get(<<"result">>, R6))),

        %% binding.register -> binding.invoke -> binding.unregister
        R7 = tcp_call(Sock, <<"7">>, <<"binding.register">>, #{
            <<"binding_type">> => <<"my_echo">>,
            <<"namespace">> => <<"default">>,
            <<"provider">> => #{<<"kind">> => <<"echo">>, <<"default_config">> => #{<<"env">> => <<"ci">>}},
            <<"methods">> => [<<"echo">>, <<"add">>]
        }),
        ?assertEqual(true, maps:get(<<"registered">>, maps:get(<<"result">>, R7))),

        R8 = tcp_call(Sock, <<"8">>, <<"binding.invoke">>, #{
            <<"worker">> => <<"payments">>,
            <<"binding_type">> => <<"my_echo">>,
            <<"method">> => <<"add">>,
            <<"args">> => [19, 23]
        }),
        ?assertEqual(42, maps:get(<<"result">>, R8)),

        %% KV via TCP RPC
        R9 = tcp_call(Sock, <<"9">>, <<"kv.put">>, #{<<"namespace">> => <<"tcp-kv">>, <<"key">> => <<"a">>, <<"value">> => <<"b">>}),
        ?assertEqual(true, maps:get(<<"ok">>, maps:get(<<"result">>, R9))),
        R10 = tcp_call(Sock, <<"10">>, <<"kv.get">>, #{<<"namespace">> => <<"tcp-kv">>, <<"key">> => <<"a">>}),
        ?assertEqual(<<"b">>, maps:get(<<"value">>, maps:get(<<"result">>, R10))),
        R11 = tcp_call(Sock, <<"11">>, <<"kv.list">>, #{<<"namespace">> => <<"tcp-kv">>}),
        ?assertEqual([#{<<"name">> => <<"a">>}], maps:get(<<"keys">>, maps:get(<<"result">>, R11))),

        %% Malformed JSON frame returns structured error without dropping connection
        ok = gen_tcp:send(Sock, <<"not valid json">>),
        {ok, ErrRaw} = gen_tcp:recv(Sock, 0, 3000),
        {ok, ErrJson} = workerd_rpc_config:json_decode(ErrRaw),
        ?assertEqual(false, maps:get(<<"ok">>, ErrJson)),
        ?assertEqual(<<"invalid_json">>, maps:get(<<"code">>, maps:get(<<"error">>, ErrJson)))
    after
        gen_tcp:close(Sock)
    end.

%%%===================================================================
%%% 2. HTTP Core & Binding Invoke Tests
%%%===================================================================

http_core_and_binding_test(#{http_port := HttpPort}) ->
    {200, _, HealthBin} = http_req(get, HttpPort, "/healthz", [], <<>>),
    {ok, Health} = workerd_rpc_config:json_decode(HealthBin),
    ?assertEqual(true, maps:get(<<"ok">>, Health)),

    {200, _, ClusterBin} = http_req(get, HttpPort, "/rpc/v1/cluster", [], <<>>),
    {ok, Cluster} = workerd_rpc_config:json_decode(ClusterBin),
    ?assertEqual(true, maps:get(<<"ok">>, Cluster)),
    ?assert(maps:get(<<"registered_bindings">>, Cluster) >= 5),

    %% Generic /rpc/v1/call
    CallBody = workerd_rpc_config:json_encode(#{<<"id">> => <<"h1">>, <<"method">> => <<"system.ping">>, <<"params">> => #{}}),
    {200, _, CallRespBin} = http_req(post, HttpPort, "/rpc/v1/call", [{"content-type", "application/json"}], CallBody),
    {ok, CallResp} = workerd_rpc_config:json_decode(CallRespBin),
    ?assertEqual(<<"h1">>, maps:get(<<"id">>, CallResp)),
    ?assertEqual(true, maps:get(<<"ok">>, CallResp)),

    %% /rpc/v1/binding/invoke with header fallback
    InvBody = workerd_rpc_config:json_encode(#{
        <<"config">> => #{<<"greeting">> => <<"hi">>},
        <<"method">> => <<"echo">>,
        <<"args">> => [<<"from-workerd">>]
    }),
    InvHeaders = [
        {"content-type", "application/json"},
        {"x-worker-name", "hello-worker"},
        {"x-binding-type", "custom_echo"},
        {"x-binding-name", "ECHO"}
    ],
    {200, _, InvRespBin} = http_req(post, HttpPort, "/rpc/v1/binding/invoke", InvHeaders, InvBody),
    {ok, InvResp} = workerd_rpc_config:json_decode(InvRespBin),
    ?assertEqual(true, maps:get(<<"ok">>, InvResp)),
    Result = maps:get(<<"result">>, InvResp),
    ?assertEqual(<<"hello-worker">>, maps:get(<<"worker">>, Result)),
    ?assertEqual([<<"from-workerd">>], maps:get(<<"args">>, Result)).

%%%===================================================================
%%% 3. HTTP KV Protocol Tests
%%%===================================================================

http_kv_protocol_test(#{http_port := HttpPort}) ->
    %% Path-namespaced: /rpc/v1/kv/:ns/values/:key and /rpc/v1/kv/:ns/keys
    {200, _, _} = http_req(put, HttpPort, "/rpc/v1/kv/ns1/values/user%3A1", [], <<"alice">>),
    {200, _, <<"alice">>} = http_req(get, HttpPort, "/rpc/v1/kv/ns1/values/user%3A1", [], <<>>),
    {200, _, KeysBin} = http_req(get, HttpPort, "/rpc/v1/kv/ns1/keys?prefix=user:", [], <<>>),
    {ok, KeysJson} = workerd_rpc_config:json_decode(KeysBin),
    ?assertEqual([#{<<"name">> => <<"user:1">>}], maps:get(<<"keys">>, KeysJson)),
    {200, _, _} = http_req(delete, HttpPort, "/rpc/v1/kv/ns1/values/user%3A1", [], <<>>),
    {404, _, _} = http_req(get, HttpPort, "/rpc/v1/kv/ns1/values/user%3A1", [], <<>>),

    %% Header-namespaced: /rpc/v1/kv/:key with X-Workerd-Binding-Namespace
    Hdr1 = [{"x-workerd-binding-namespace", "ns2"}],
    {200, _, _} = http_req(put, HttpPort, "/rpc/v1/kv/session-1", Hdr1, <<"tok">>),
    {200, _, <<"tok">>} = http_req(get, HttpPort, "/rpc/v1/kv/session-1", Hdr1, <<>>),

    %% Direct workerd kvNamespace ExternalServer root paths with X-KV-Namespace + chunked body!
    {ok, RawSock} = gen_tcp:connect("127.0.0.1", HttpPort, [binary, {packet, raw}, {active, false}], 3000),
    try
        ChunkedReq =
            <<"PUT /chunked-key HTTP/1.1\r\n"
              "Host: localhost\r\n"
              "X-KV-Namespace: workerd-kv\r\n"
              "Transfer-Encoding: chunked\r\n"
              "Connection: close\r\n"
              "\r\n"
              "5\r\nhello\r\n"
              "6\r\n world\r\n"
              "0\r\n\r\n">>,
        ok = gen_tcp:send(RawSock, ChunkedReq),
        RespRaw = recv_until_closed(RawSock, <<>>),
        ?assertNotEqual(nomatch, binary:match(RespRaw, <<"200 OK">>))
    after
        gen_tcp:close(RawSock)
    end,
    {200, _, <<"hello world">>} = http_req(get, HttpPort, "/chunked-key", [{"x-kv-namespace", "workerd-kv"}], <<>>),
    {200, _, RootListBin} = http_req(get, HttpPort, "/?prefix=chunked", [{"x-kv-namespace", "workerd-kv"}], <<>>),
    {ok, RootList} = workerd_rpc_config:json_decode(RootListBin),
    ?assertEqual([#{<<"name">> => <<"chunked-key">>}], maps:get(<<"keys">>, RootList)).

%%%===================================================================
%%% 4. HTTP Queue Protocol Tests
%%%===================================================================

http_queue_protocol_test(#{http_port := HttpPort}) ->
    %% /rpc/v1/queue/:queue/messages
    {200, _, _} = http_req(
        post, HttpPort, "/rpc/v1/queue/jobs/messages",
        [{"content-type", "application/json"}],
        <<"{\"job\":\"resize\",\"id\":1}">>
    ),
    %% /rpc/v1/queue/batch with X-Queue-Name
    {200, _, _} = http_req(
        post, HttpPort, "/rpc/v1/queue/batch",
        [{"content-type", "application/json"}, {"x-queue-name", "jobs"}],
        <<"{\"messages\":[{\"id\":2},{\"id\":3}]}">>
    ),
    %% Direct workerd queue ExternalServer /message with X-Queue-Name
    {200, _, _} = http_req(
        post, HttpPort, "/message",
        [{"content-type", "application/json"}, {"x-queue-name", "jobs"}, {"x-msg-fmt", "json"}],
        <<"{\"id\":4}">>
    ),
    {200, _, ListBin} = http_req(get, HttpPort, "/rpc/v1/queue/jobs/messages?limit=10", [], <<>>),
    {ok, ListJson} = workerd_rpc_config:json_decode(ListBin),
    ?assertEqual(4, length(maps:get(<<"messages">>, ListJson))).

%%%===================================================================
%%% 5. HTTP Tail Ingestion & Live SSE Stream Test
%%%===================================================================

http_tail_sse_test(#{http_port := HttpPort}) ->
    {ok, SseSock} = gen_tcp:connect("127.0.0.1", HttpPort, [binary, {packet, raw}, {active, false}], 3000),
    try
        Req = <<"GET /rpc/v1/tail/sse-demo/stream HTTP/1.1\r\nHost: localhost\r\n\r\n">>,
        ok = gen_tcp:send(SseSock, Req),
        InitData = recv_until_match(SseSock, <<>>, <<": connected\n\n">>, 3000),
        ?assertNotEqual(nomatch, binary:match(InitData, <<"200 OK">>)),
        ?assertNotEqual(nomatch, binary:match(InitData, <<"text/event-stream">>)),

        %% Publish a trace event via POST /rpc/v1/tail/:worker
        TraceBody = workerd_rpc_config:json_encode(#{
            <<"events">> => [#{
                <<"outcome">> => <<"ok">>,
                <<"logs">> => [#{<<"level">> => <<"log">>, <<"message">> => [<<"hello sse">>]}]
            }]
        }),
        {200, _, PubBin} = http_req(post, HttpPort, "/rpc/v1/tail/sse-demo", [{"content-type", "application/json"}], TraceBody),
        {ok, PubJson} = workerd_rpc_config:json_decode(PubBin),
        ?assertEqual(1, maps:get(<<"accepted">>, PubJson)),
        ?assert(maps:get(<<"subscribers">>, PubJson) >= 1),

        %% Verify SSE frame arrives + keepalive heartbeat
        SseStream = recv_until_match(SseSock, <<>>, <<"hello sse">>, 3000),
        ?assertNotEqual(nomatch, binary:match(SseStream, <<"event: tail\ndata: ">>)),

        KeepAlive = recv_until_match(SseSock, <<>>, <<": keepalive\n\n">>, 1500),
        ?assertNotEqual(nomatch, binary:match(KeepAlive, <<": keepalive\n\n">>)),

        %% Verify history endpoint
        {200, _, HistBin} = http_req(get, HttpPort, "/rpc/v1/tail/history/sse-demo?limit=10", [], <<>>),
        {ok, HistJson} = workerd_rpc_config:json_decode(HistBin),
        ?assertEqual(1, length(maps:get(<<"events">>, HistJson)))
    after
        gen_tcp:close(SseSock)
    end.

%%%===================================================================
%%% 6. Mock Redis RESP2 Server + Provider Integration Test
%%%===================================================================

mock_redis_provider_test(#{http_port := HttpPort}) ->
    {MockPid, MockPort} = start_mock_redis(<<"redis-pass">>),
    try
        Endpoint = iolist_to_binary(io_lib:format("redis://:redis-pass@127.0.0.1:~p", [MockPort])),
        {ok, _} = workerd_rpc_registry:binding_register(#{
            <<"binding_type">> => <<"real_redis">>,
            <<"namespace">> => <<"default">>,
            <<"provider">> => #{
                <<"kind">> => <<"redis">>,
                <<"endpoint">> => Endpoint,
                <<"timeout_ms">> => 3000
            }
        }),

        ?assertEqual(<<"OK">>, invoke_http_binding(HttpPort, <<"real_redis">>, <<"set">>, [<<"k1">>, <<"v1">>, 60])),
        ?assertEqual(<<"v1">>, invoke_http_binding(HttpPort, <<"real_redis">>, <<"get">>, [<<"k1">>])),
        ?assertEqual(1, invoke_http_binding(HttpPort, <<"real_redis">>, <<"incr">>, [<<"counter">>])),
        ?assertEqual(2, invoke_http_binding(HttpPort, <<"real_redis">>, <<"incr">>, [<<"counter">>])),
        ?assertEqual(<<"PONG">>, invoke_http_binding(HttpPort, <<"real_redis">>, <<"cmd">>, [<<"PING">>])),
        ?assertEqual(1, invoke_http_binding(HttpPort, <<"real_redis">>, <<"del">>, [<<"k1">>])),
        ?assertEqual(null, invoke_http_binding(HttpPort, <<"real_redis">>, <<"get">>, [<<"k1">>]))
    after
        MockPid ! stop,
        ok = workerd_rpc_registry:binding_unregister(<<"default">>, <<"real_redis">>)
    end.

%%%===================================================================
%%% 7. Mock HTTP Service Provider Integration Test
%%%===================================================================

mock_http_provider_test(#{http_port := HttpPort}) ->
    {MockPid, MockPort} = start_mock_http(),
    try
        BaseUrl = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        {ok, _} = workerd_rpc_registry:binding_register(#{
            <<"binding_type">> => <<"ext_http">>,
            <<"namespace">> => <<"default">>,
            <<"provider">> => #{
                <<"kind">> => <<"http_service">>,
                <<"endpoint">> => BaseUrl,
                <<"headers">> => #{<<"X-Custom-Hdr">> => <<"erlang-rpc">>},
                <<"secret">> => <<"svc-secret">>,
                <<"timeout_ms">> => 3000
            }
        }),

        %% RPC mode (non-HTTP method name)
        RpcRes = invoke_http_binding(HttpPort, <<"ext_http">>, <<"compute">>, [10, 20]),
        ?assertEqual(<<"compute">>, maps:get(<<"received_method">>, RpcRes)),
        ?assertEqual([10, 20], maps:get(<<"received_args">>, RpcRes)),
        ?assertEqual(<<"Bearer svc-secret">>, maps:get(<<"auth">>, RpcRes)),

        %% Raw HTTP mode
        RawRes = invoke_http_binding(HttpPort, <<"ext_http">>, <<"get">>, [<<"/items/42">>]),
        ?assertEqual(200, maps:get(<<"status">>, RawRes)),
        ?assertNotEqual(nomatch, binary:match(maps:get(<<"body">>, RawRes), <<"/items/42">>))
    after
        MockPid ! stop,
        ok = workerd_rpc_registry:binding_unregister(<<"default">>, <<"ext_http">>)
    end.

%%%===================================================================
%%% 8. Auth Enforcement Test (TCP + HTTP)
%%%===================================================================

auth_enforcement_test(#{tcp_port := TcpPort, http_port := HttpPort}) ->
    application:set_env(workerd_rpc, auth_token, <<"top-secret">>),
    try
        %% /healthz stays unauthenticated for K8s probes
        {200, _, _} = http_req(get, HttpPort, "/healthz", [], <<>>),

        %% Protected HTTP endpoint rejected without token
        {401, _, _} = http_req(get, HttpPort, "/rpc/v1/cluster", [], <<>>),
        %% Accepted via X-Workerd-Operator-Token
        {200, _, _} = http_req(get, HttpPort, "/rpc/v1/cluster", [{"x-workerd-operator-token", "top-secret"}], <<>>),
        %% Accepted via Authorization: Bearer
        {200, _, _} = http_req(get, HttpPort, "/rpc/v1/cluster", [{"authorization", "Bearer top-secret"}], <<>>),

        %% TCP RPC rejected without auth_token, accepted with it
        {ok, Sock} = gen_tcp:connect("127.0.0.1", TcpPort, [binary, {packet, 4}, {active, false}], 3000),
        try
            Unauth = tcp_call(Sock, <<"a1">>, <<"system.ping">>, #{}),
            ?assertEqual(false, maps:get(<<"ok">>, Unauth)),
            ?assertEqual(<<"unauthorized">>, maps:get(<<"code">>, maps:get(<<"error">>, Unauth))),

            AuthReq = workerd_rpc_config:json_encode(#{
                <<"id">> => <<"a2">>,
                <<"method">> => <<"system.ping">>,
                <<"auth_token">> => <<"top-secret">>,
                <<"params">> => #{}
            }),
            ok = gen_tcp:send(Sock, AuthReq),
            {ok, Raw} = gen_tcp:recv(Sock, 0, 3000),
            {ok, AuthResp} = workerd_rpc_config:json_decode(Raw),
            ?assertEqual(true, maps:get(<<"ok">>, AuthResp))
        after
            gen_tcp:close(Sock)
        end
    after
        application:set_env(workerd_rpc, auth_token, <<>>)
    end.

%%%===================================================================
%%% Test Helpers & Mock Servers
%%%===================================================================

tcp_call(Sock, Id, Method, Params) ->
    Bin = workerd_rpc_config:json_encode(#{<<"id">> => Id, <<"method">> => Method, <<"params">> => Params}),
    ok = gen_tcp:send(Sock, Bin),
    {ok, RespBin} = gen_tcp:recv(Sock, 0, 3000),
    {ok, Resp} = workerd_rpc_config:json_decode(RespBin),
    Resp.

http_req(Method, Port, Path, Headers, Body) ->
    Url = lists:flatten(io_lib:format("http://127.0.0.1:~p~s", [Port, Path])),
    Req = case Method of
        M when M =:= get; M =:= delete; M =:= head ->
            {Url, Headers};
        _ ->
            CT = proplists:get_value("content-type", Headers, "application/octet-stream"),
            {Url, Headers, CT, Body}
    end,
    {ok, {{_, Status, _}, RespHeaders, RespBody}} =
        httpc:request(Method, Req, [{timeout, 3000}], [{body_format, binary}]),
    {Status, RespHeaders, RespBody}.

invoke_http_binding(HttpPort, BindingType, Method, Args) ->
    Body = workerd_rpc_config:json_encode(#{
        <<"worker">> => <<"test-worker">>,
        <<"binding_type">> => BindingType,
        <<"binding_name">> => <<"TEST">>,
        <<"method">> => Method,
        <<"args">> => Args
    }),
    {200, _, RespBin} = http_req(post, HttpPort, "/rpc/v1/binding/invoke", [{"content-type", "application/json"}], Body),
    {ok, Resp} = workerd_rpc_config:json_decode(RespBin),
    ?assertEqual(true, maps:get(<<"ok">>, Resp)),
    maps:get(<<"result">>, Resp).

recv_until_closed(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 2000) of
        {ok, Chunk} -> recv_until_closed(Sock, <<Acc/binary, Chunk/binary>>);
        {error, closed} -> Acc;
        {error, _} -> Acc
    end.

recv_until_match(Sock, Acc, Needle, TimeoutMs) ->
    case binary:match(Acc, Needle) of
        nomatch ->
            case gen_tcp:recv(Sock, 0, TimeoutMs) of
                {ok, Chunk} ->
                    recv_until_match(Sock, <<Acc/binary, Chunk/binary>>, Needle, TimeoutMs);
                {error, Reason} ->
                    error({recv_until_match_failed, Needle, Reason, Acc})
            end;
        _ ->
            Acc
    end.

%% --- In-process Mock Redis RESP2 Server ---

start_mock_redis(ExpectedPass) ->
    Parent = self(),
    Pid = spawn(fun() ->
        Tab = ets:new(mock_redis_store, [set, public]),
        {ok, LSock} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}]),
        {ok, Port} = inet:port(LSock),
        Parent ! {mock_redis_ready, self(), Port},
        mock_redis_accept(LSock, Tab, ExpectedPass),
        gen_tcp:close(LSock),
        ets:delete(Tab)
    end),
    receive
        {mock_redis_ready, Pid, Port} -> {Pid, Port}
    after 3000 ->
        error(mock_redis_start_timeout)
    end.

mock_redis_accept(LSock, Tab, ExpectedPass) ->
    receive
        stop -> ok
    after 0 ->
        case gen_tcp:accept(LSock, 50) of
            {ok, Sock} ->
                spawn(fun() -> mock_redis_conn(Sock, <<>>, Tab, ExpectedPass, false) end),
                mock_redis_accept(LSock, Tab, ExpectedPass);
            {error, timeout} ->
                mock_redis_accept(LSock, Tab, ExpectedPass);
            {error, _} ->
                ok
        end
    end.

mock_redis_conn(Sock, Buf, Tab, ExpectedPass, Authed) ->
    case parse_resp_array(Sock, Buf) of
        {ok, CmdParts, Rest} ->
            {Reply, NewAuthed} = eval_mock_redis(CmdParts, Tab, ExpectedPass, Authed),
            ok = gen_tcp:send(Sock, Reply),
            mock_redis_conn(Sock, Rest, Tab, ExpectedPass, NewAuthed);
        {error, _} ->
            gen_tcp:close(Sock)
    end.

eval_mock_redis([<<"AUTH">>, Pass], _Tab, ExpectedPass, _Authed) ->
    case Pass =:= ExpectedPass of
        true -> {<<"+OK\r\n">>, true};
        false -> {<<"-ERR invalid password\r\n">>, false}
    end;
eval_mock_redis(_Cmd, _Tab, _ExpectedPass, false) ->
    {<<"-NOAUTH Authentication required\r\n">>, false};
eval_mock_redis([<<"PING">>], _Tab, _Pass, true) ->
    {<<"+PONG\r\n">>, true};
eval_mock_redis([<<"SET">>, K, V | _], Tab, _Pass, true) ->
    ets:insert(Tab, {K, V}),
    {<<"+OK\r\n">>, true};
eval_mock_redis([<<"GET">>, K], Tab, _Pass, true) ->
    case ets:lookup(Tab, K) of
        [{_, V}] ->
            Len = integer_to_binary(byte_size(V)),
            {<<"$", Len/binary, "\r\n", V/binary, "\r\n">>, true};
        [] ->
            {<<"$-1\r\n">>, true}
    end;
eval_mock_redis([<<"INCR">>, K], Tab, _Pass, true) ->
    Cur = case ets:lookup(Tab, K) of
        [{_, V}] -> binary_to_integer(V);
        [] -> 0
    end,
    Next = Cur + 1,
    ets:insert(Tab, {K, integer_to_binary(Next)}),
    {<<":", (integer_to_binary(Next))/binary, "\r\n">>, true};
eval_mock_redis([<<"DEL">> | Keys], Tab, _Pass, true) ->
    N = lists:foldl(
        fun(K, Acc) ->
            case ets:lookup(Tab, K) of
                [{_, _}] -> ets:delete(Tab, K), Acc + 1;
                [] -> Acc
            end
        end,
        0,
        Keys
    ),
    {<<":", (integer_to_binary(N))/binary, "\r\n">>, true};
eval_mock_redis(_, _Tab, _Pass, true) ->
    {<<"-ERR unknown command\r\n">>, true}.

parse_resp_array(Sock, Buf) ->
    case read_crlf(Sock, Buf) of
        {ok, <<"*", CountBin/binary>>, Rest} ->
            Count = binary_to_integer(CountBin),
            read_bulk_items(Sock, Rest, Count, []);
        Err ->
            Err
    end.

read_bulk_items(_Sock, Buf, 0, Acc) ->
    {ok, lists:reverse(Acc), Buf};
read_bulk_items(Sock, Buf, N, Acc) ->
    case read_crlf(Sock, Buf) of
        {ok, <<"$", LenBin/binary>>, Rest} ->
            Len = binary_to_integer(LenBin),
            case read_bytes(Sock, Rest, Len + 2) of
                {ok, <<Val:Len/binary, "\r\n", After/binary>>} ->
                    read_bulk_items(Sock, After, N - 1, [Val | Acc]);
                Err ->
                    Err
            end;
        Err ->
            Err
    end.

read_crlf(Sock, Buf) ->
    case binary:split(Buf, <<"\r\n">>) of
        [Line, Rest] -> {ok, Line, Rest};
        [_] ->
            case gen_tcp:recv(Sock, 0, 2000) of
                {ok, Chunk} -> read_crlf(Sock, <<Buf/binary, Chunk/binary>>);
                Err -> Err
            end
    end.

read_bytes(_Sock, Buf, Needed) when byte_size(Buf) >= Needed ->
    {ok, Buf};
read_bytes(Sock, Buf, Needed) ->
    case gen_tcp:recv(Sock, 0, 2000) of
        {ok, Chunk} -> read_bytes(Sock, <<Buf/binary, Chunk/binary>>, Needed);
        Err -> Err
    end.

%% --- In-process Mock HTTP Service ---

start_mock_http() ->
    Parent = self(),
    Pid = spawn(fun() ->
        {ok, LSock} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}]),
        {ok, Port} = inet:port(LSock),
        Parent ! {mock_http_ready, self(), Port},
        mock_http_accept(LSock),
        gen_tcp:close(LSock)
    end),
    receive
        {mock_http_ready, Pid, Port} -> {Pid, Port}
    after 3000 ->
        error(mock_http_start_timeout)
    end.

mock_http_accept(LSock) ->
    receive
        stop -> ok
    after 0 ->
        case gen_tcp:accept(LSock, 50) of
            {ok, Sock} ->
                spawn(fun() -> mock_http_conn(Sock) end),
                mock_http_accept(LSock);
            {error, timeout} ->
                mock_http_accept(LSock);
            {error, _} ->
                ok
        end
    end.

mock_http_conn(Sock) ->
    case recv_http_raw(Sock, <<>>) of
        {ok, Method, Path, Headers, Body} ->
            RespBody = case Method of
                <<"POST">> ->
                    {ok, ReqJson} = workerd_rpc_config:json_decode(Body),
                    workerd_rpc_config:json_encode(#{
                        <<"ok">> => true,
                        <<"result">> => #{
                            <<"received_method">> => maps:get(<<"method">>, ReqJson, <<>>),
                            <<"received_args">> => maps:get(<<"args">>, ReqJson, []),
                            <<"auth">> => maps:get(<<"authorization">>, Headers, <<>>),
                            <<"custom">> => maps:get(<<"x-custom-hdr">>, Headers, <<>>)
                        }
                    });
                _ ->
                    workerd_rpc_config:json_encode(#{
                        <<"path">> => Path,
                        <<"auth">> => maps:get(<<"authorization">>, Headers, <<>>)
                    })
            end,
            Resp = [
                <<"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ">>,
                integer_to_binary(byte_size(RespBody)),
                <<"\r\nConnection: close\r\n\r\n">>,
                RespBody
            ],
            _ = gen_tcp:send(Sock, Resp),
            gen_tcp:close(Sock);
        _ ->
            gen_tcp:close(Sock)
    end.

recv_http_raw(Sock, Buf) ->
    case binary:split(Buf, <<"\r\n\r\n">>) of
        [HdrBlock, Rest] ->
            [ReqLine | HdrLines] = binary:split(HdrBlock, <<"\r\n">>, [global]),
            [Method, Path, _Vsn] = binary:split(ReqLine, <<" ">>, [global]),
            Headers = lists:foldl(
                fun(L, Acc) ->
                    case binary:split(L, <<":">>) of
                        [K, V] -> Acc#{string:lowercase(string:trim(K)) => string:trim(V)};
                        _ -> Acc
                    end
                end,
                #{},
                HdrLines
            ),
            CL = workerd_rpc_config:to_integer(maps:get(<<"content-length">>, Headers, 0), 0),
            case read_bytes(Sock, Rest, CL) of
                {ok, <<Body:CL/binary, _/binary>>} ->
                    {ok, Method, Path, Headers, Body};
                Err ->
                    Err
            end;
        [_] ->
            case gen_tcp:recv(Sock, 0, 2000) of
                {ok, Chunk} -> recv_http_raw(Sock, <<Buf/binary, Chunk/binary>>);
                Err -> Err
            end
    end.
