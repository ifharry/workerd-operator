-module(workerd_rpc_native_bindings_tests).
-include_lib("eunit/include/eunit.hrl").

hlc_crdt_unit_test() ->
    H0 = workerd_rpc_hlc:zero(<<"pop-a">>),
    H1 = workerd_rpc_hlc:tick(H0, <<"pop-a">>),
    H2 = workerd_rpc_hlc:tick(H1, <<"pop-a">>),
    ?assertEqual(gt, workerd_rpc_hlc:compare(H2, H1)),
    ?assertEqual(lt, workerd_rpc_hlc:compare(H1, H2)),
    ?assertEqual(eq, workerd_rpc_hlc:compare(H1, H1)),
    %% Tie-breaking by pop_id is strictly deterministic
    A = #{<<"wall_ms">> => 1000, <<"logical">> => 1, <<"pop_id">> => <<"pop-a">>},
    B = #{<<"wall_ms">> => 1000, <<"logical">> => 1, <<"pop_id">> => <<"pop-b">>},
    ?assertEqual(gt, workerd_rpc_hlc:compare(B, A)),
    ?assertEqual(lt, workerd_rpc_hlc:compare(A, B)).

cron_matcher_unit_test() ->
    ?assert(workerd_rpc_cron:matches_cron(<<"* * * * *">>, {{2026, 12, 8}, {14, 35, 0}})),
    ?assert(workerd_rpc_cron:matches_cron(<<"*/5 * * * *">>, {{2026, 12, 8}, {14, 35, 0}})),
    ?assertNot(workerd_rpc_cron:matches_cron(<<"*/5 * * * *">>, {{2026, 12, 8}, {14, 36, 0}})),
    %% 2026-12-08 is Tuesday (dow = 2)
    ?assert(workerd_rpc_cron:matches_cron(<<"35 9-17 8 12 1-5">>, {{2026, 12, 8}, {14, 35, 0}})),
    ?assertNot(workerd_rpc_cron:matches_cron(<<"35 9-17 8 12 6,0">>, {{2026, 12, 8}, {14, 35, 0}})).

native_bindings_test_() ->
    {setup,
     fun() ->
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
         application:stop(workerd_rpc)
     end,
     fun(Ctx) ->
         [
             {"Durable Objects storage, transactions, locks & alarms", fun() -> do_test(Ctx) end},
             {"R2 buckets, objects, metadata, delimiter list & multipart", fun() -> r2_test(Ctx) end},
             {"D1 SQL engine (CREATE/INSERT/SELECT/UPDATE/DELETE/batch/exec)", fun() -> d1_test(Ctx) end},
             {"Queue consumer delivery, retries & DLQ", fun() -> queue_consumer_test(Ctx) end},
             {"Analytics Engine write & query", fun() -> analytics_test(Ctx) end},
             {"Rate Limiting sliding window", fun() -> ratelimit_test(Ctx) end},
             {"Hyperdrive, Assets & Cron trigger dispatch", fun() -> hyperdrive_assets_cron_test(Ctx) end}
         ]
     end}.

%%%===================================================================
%%% 1. Durable Objects
%%%===================================================================

do_test(#{http_port := Port}) ->
    Base = "/rpc/v1/do/COUNTER/obj-1",
    %% Put & Get & List
    {200, _, _} = http_json(post, Port, Base ++ "/storage/put", #{<<"entries">> => #{<<"a">> => 1, <<"b">> => <<"two">>, <<"c">> => 3}}),
    {200, _, G1} = http_json(post, Port, Base ++ "/storage/get", #{<<"key">> => <<"b">>}),
    ?assertEqual(<<"two">>, maps:get(<<"value">>, G1)),
    {200, _, L1} = http_json(post, Port, Base ++ "/storage/list", #{<<"limit">> => 2, <<"reverse">> => true}),
    ?assertEqual(#{<<"c">> => 3, <<"b">> => <<"two">>}, maps:get(<<"entries">>, L1)),

    %% Atomic transaction
    {200, _, _} = http_json(post, Port, Base ++ "/storage/transaction", #{
        <<"ops">> => [
            #{<<"op">> => <<"put">>, <<"key">> => <<"tx_key">>, <<"value">> => <<"ok">>},
            #{<<"op">> => <<"delete">>, <<"key">> => <<"a">>}
        ]
    }),
    {200, _, GA} = http_json(post, Port, Base ++ "/storage/get", #{<<"key">> => <<"a">>}),
    ?assertEqual(false, maps:get(<<"found">>, GA)),
    {200, _, GTx} = http_json(post, Port, Base ++ "/storage/get", #{<<"key">> => <<"tx_key">>}),
    ?assertEqual(<<"ok">>, maps:get(<<"value">>, GTx)),

    %% Single-owner lock acquire, conflict 409, and release
    {200, _, Lock1} = http_json(post, Port, Base ++ "/lock", #{<<"owner">> => <<"pod-1">>, <<"ttl_ms">> => 5000}),
    ?assertEqual(true, maps:get(<<"acquired">>, Lock1)),
    Tok = maps:get(<<"token">>, Lock1),
    {409, _, Lock2} = http_json(post, Port, Base ++ "/lock", #{<<"owner">> => <<"pod-2">>, <<"ttl_ms">> => 5000}),
    ?assertEqual(false, maps:get(<<"acquired">>, Lock2)),
    {200, _, Rel} = http_json(post, Port, Base ++ "/lock", #{<<"action">> => <<"release">>, <<"token">> => Tok}),
    ?assertEqual(true, maps:get(<<"released">>, Rel)),

    %% Alarm set + live leader-only alarm dispatch
    ok = pg:join(workerd_rpc_pg, {do_alarm, <<"COUNTER">>, <<"obj-1">>}, self()),
    FireAt = erlang:system_time(millisecond) + 100,
    {200, _, _} = http_json(post, Port, Base ++ "/storage/alarm", #{<<"scheduled_ms">> => FireAt}),
    {200, _, AlGet} = http_json(get, Port, Base ++ "/storage/alarm", undefined),
    ?assertEqual(FireAt, maps:get(<<"scheduled_ms">>, AlGet)),
    receive
        {do_alarm, <<"COUNTER">>, <<"obj-1">>, Ev} ->
            ?assertEqual(FireAt, maps:get(<<"scheduled_ms">>, Ev))
    after 2000 ->
        error(do_alarm_did_not_fire)
    end,
    ok = pg:leave(workerd_rpc_pg, {do_alarm, <<"COUNTER">>, <<"obj-1">>}, self()).

%%%===================================================================
%%% 2. R2 Object Storage
%%%===================================================================

r2_test(#{http_port := Port}) ->
    {200, _, _} = http_req(put, Port, "/rpc/v1/r2/buckets/media", [], <<>>),
    PutHdrs = [
        {"content-type", "text/plain"},
        {"x-r2-meta-author", "harry"}
    ],
    {200, _, PutBin} = http_req(put, Port, "/rpc/v1/r2/media/objects/photos/2026/a.txt", PutHdrs, <<"hello r2">>),
    {ok, PutJson} = workerd_rpc_config:json_decode(PutBin),
    ?assertEqual(8, maps:get(<<"size">>, PutJson)),

    {200, _, _} = http_req(put, Port, "/rpc/v1/r2/media/objects/photos/2026/b.txt", PutHdrs, <<"second">>),
    {200, _, _} = http_req(put, Port, "/rpc/v1/r2/media/objects/root.txt", PutHdrs, <<"root">>),

    %% GET & HEAD
    {200, GetHdrs, <<"hello r2">>} = http_req(get, Port, "/rpc/v1/r2/media/objects/photos/2026/a.txt", [], <<>>),
    ?assertEqual("harry", proplists:get_value("x-r2-meta-author", GetHdrs)),
    {200, HeadHdrs, <<>>} = http_req(head, Port, "/rpc/v1/r2/media/objects/photos/2026/a.txt", [], <<>>),
    ?assertEqual("8", proplists:get_value("content-length", HeadHdrs)),

    %% List with delimiter
    {200, _, ListJson} = http_json(get, Port, "/rpc/v1/r2/media/objects?delimiter=/", undefined),
    ?assertEqual([<<"photos/">>], maps:get(<<"delimited_prefixes">>, ListJson)),
    ?assertEqual(1, length(maps:get(<<"objects">>, ListJson))),

    %% Multipart upload
    {200, _, MpInit} = http_json(post, Port, "/rpc/v1/r2/media/multipart/big/file.bin", #{}),
    UploadId = binary_to_list(maps:get(<<"upload_id">>, MpInit)),
    {200, _, _} = http_req(put, Port, "/rpc/v1/r2/media/multipart-upload/" ++ UploadId ++ "/1", [], <<"part-1-">>),
    {200, _, _} = http_req(put, Port, "/rpc/v1/r2/media/multipart-upload/" ++ UploadId ++ "/2", [], <<"part-2">>),
    {200, _, MpDone} = http_json(post, Port, "/rpc/v1/r2/media/multipart-upload/" ++ UploadId ++ "/complete", #{
        <<"parts">> => [#{<<"part_number">> => 1}, #{<<"part_number">> => 2}]
    }),
    ?assertEqual(13, maps:get(<<"size">>, MpDone)),
    {200, _, <<"part-1-part-2">>} = http_req(get, Port, "/rpc/v1/r2/media/objects/big/file.bin", [], <<>>).

%%%===================================================================
%%% 3. D1 SQL Database
%%%===================================================================

d1_test(#{http_port := Port}) ->
    Base = "/rpc/v1/d1/app-db",
    %% Multi-statement exec
    {200, _, ExecRes} = http_json(post, Port, Base ++ "/exec", #{
        <<"sql">> => <<"CREATE TABLE IF NOT EXISTS users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, score INTEGER); "
                       "INSERT INTO users (name, score) VALUES ('alice', 10);">>
    }),
    ?assertEqual(2, maps:get(<<"count">>, ExecRes)),

    %% Parameterized INSERT via batch
    {200, _, BatchRes} = http_json(post, Port, Base ++ "/batch", #{
        <<"statements">> => [
            #{<<"sql">> => <<"INSERT INTO users (name, score) VALUES (?, ?)">>, <<"params">> => [<<"bob">>, 25]},
            #{<<"sql">> => <<"INSERT INTO users (name, score) VALUES (?, ?)">>, <<"params">> => [<<"carol">>, 40]}
        ]
    }),
    ?assertEqual(2, length(maps:get(<<"results">>, BatchRes))),

    %% SELECT with WHERE, ORDER BY DESC, LIMIT
    {200, _, SelRes} = http_json(post, Port, Base ++ "/query", #{
        <<"sql">> => <<"SELECT name, score FROM users WHERE score >= ? ORDER BY score DESC LIMIT 2">>,
        <<"params">> => [20]
    }),
    ?assertEqual([
        #{<<"name">> => <<"carol">>, <<"score">> => 40},
        #{<<"name">> => <<"bob">>, <<"score">> => 25}
    ], maps:get(<<"results">>, SelRes)),

    %% UPDATE + COUNT(*) + DELETE
    {200, _, UpdRes} = http_json(post, Port, Base ++ "/query", #{
        <<"sql">> => <<"UPDATE users SET score = score + ? WHERE name = ?">>,
        <<"params">> => [5, <<"bob">>]
    }),
    ?assertEqual(1, maps:get(<<"changes">>, maps:get(<<"meta">>, UpdRes))),

    {200, _, DelRes} = http_json(post, Port, Base ++ "/query", #{
        <<"sql">> => <<"DELETE FROM users WHERE name = ?">>,
        <<"params">> => [<<"alice">>]
    }),
    ?assertEqual(1, maps:get(<<"changes">>, maps:get(<<"meta">>, DelRes))),

    {200, _, CntRes} = http_json(post, Port, Base ++ "/query", #{
        <<"sql">> => <<"SELECT COUNT(*) AS total FROM users">>,
        <<"params">> => []
    }),
    ?assertEqual([#{<<"total">> => 2}], maps:get(<<"results">>, CntRes)).

%%%===================================================================
%%% 4. Queue Consumer Delivery, Retries & DLQ
%%%===================================================================

queue_consumer_test(#{http_port := Port}) ->
    Self = self(),
    {OkMockPid, OkMockPort} = start_callback_http(200, fun(Body) -> Self ! {queue_delivered, Body} end),
    {FailMockPid, FailMockPort} = start_callback_http(500, fun(_) -> ok end),
    try
        OkUrl = iolist_to_binary(io_lib:format("http://127.0.0.1:~p/__workerd_queue", [OkMockPort])),
        {200, _, _} = http_json(post, Port, "/rpc/v1/queue/orders/consumers", #{
            <<"worker">> => <<"orders-consumer">>,
            <<"target_url">> => OkUrl,
            <<"max_batch_size">> => 5
        }),
        {200, _, _} = http_json(post, Port, "/rpc/v1/queue/orders/messages", #{<<"order_id">> => 777}),
        receive
            {queue_delivered, DeliveredBody} ->
                {ok, Dec} = workerd_rpc_config:json_decode(DeliveredBody),
                ?assertEqual(<<"orders">>, maps:get(<<"queue">>, Dec)),
                ?assertEqual(1, length(maps:get(<<"messages">>, Dec)))
        after 3000 ->
            error(queue_consumer_delivery_timeout)
        end,

        %% Failing consumer -> retries -> DLQ
        FailUrl = iolist_to_binary(io_lib:format("http://127.0.0.1:~p/__workerd_queue", [FailMockPort])),
        {200, _, _} = http_json(post, Port, "/rpc/v1/queue/badq/consumers", #{
            <<"worker">> => <<"bad-consumer">>,
            <<"target_url">> => FailUrl,
            <<"max_retries">> => 2
        }),
        {200, _, _} = http_json(post, Port, "/rpc/v1/queue/badq/messages", #{<<"poison">> => true}),
        ok = wait_until(fun() ->
            Stats = workerd_rpc_queue:stats(<<"badq">>),
            maps:get(<<"dlq_count">>, Stats) >= 1
        end, 3000),
        ?assertEqual(1, length(workerd_rpc_queue:dlq_list(<<"badq">>, 10)))
    after
        OkMockPid ! stop,
        FailMockPid ! stop
    end.

%%%===================================================================
%%% 5. Analytics Engine
%%%===================================================================

analytics_test(#{http_port := Port}) ->
    {200, _, _} = http_json(post, Port, "/rpc/v1/analytics/http_metrics/write", #{
        <<"blobs">> => [<<"/api/users">>, <<"GET">>],
        <<"doubles">> => [200, 12.5],
        <<"indexes">> => [<<"pop-east">>]
    }),
    {200, _, _} = http_json(post, Port, "/rpc/v1/analytics/http_metrics/write", #{
        <<"blobs">> => [<<"/api/orders">>, <<"POST">>],
        <<"doubles">> => [201, 45.0],
        <<"indexes">> => [<<"pop-west">>]
    }),
    {200, _, QRes} = http_json(get, Port, "/rpc/v1/analytics/http_metrics/query?index=pop-east&limit=10", undefined),
    ?assertEqual(1, maps:get(<<"rows">>, QRes)),
    [Pt] = maps:get(<<"data">>, QRes),
    ?assertEqual([<<"/api/users">>, <<"GET">>], maps:get(<<"blobs">>, Pt)).

%%%===================================================================
%%% 6. Rate Limiting
%%%===================================================================

ratelimit_test(#{http_port := Port}) ->
    Req = #{<<"key">> => <<"ip:1.2.3.4">>, <<"limit">> => 2, <<"period">> => 1},
    {200, _, R1} = http_json(post, Port, "/rpc/v1/ratelimit/api-rl/check", Req),
    ?assertEqual(true, maps:get(<<"success">>, maps:get(<<"result">>, R1))),
    {200, _, R2} = http_json(post, Port, "/rpc/v1/ratelimit/api-rl/check", Req),
    ?assertEqual(true, maps:get(<<"success">>, maps:get(<<"result">>, R2))),
    {200, _, R3} = http_json(post, Port, "/rpc/v1/ratelimit/api-rl/check", Req),
    ?assertEqual(false, maps:get(<<"success">>, maps:get(<<"result">>, R3))),
    timer:sleep(1100),
    {200, _, R4} = http_json(post, Port, "/rpc/v1/ratelimit/api-rl/check", Req),
    ?assertEqual(true, maps:get(<<"success">>, maps:get(<<"result">>, R4))).

%%%===================================================================
%%% 7. Hyperdrive, Assets & Cron Triggers
%%%===================================================================

hyperdrive_assets_cron_test(#{http_port := Port}) ->
    %% Hyperdrive
    {200, _, HdPut} = http_json(put, Port, "/rpc/v1/hyperdrive/hd-prod", #{
        <<"connectionString">> => <<"postgres://appuser:s3cr3t@pg.internal:5433/prod">>
    }),
    Hd = maps:get(<<"hyperdrive">>, HdPut),
    ?assertEqual(<<"pg.internal">>, maps:get(<<"host">>, Hd)),
    ?assertEqual(5433, maps:get(<<"port">>, Hd)),
    ?assertEqual(<<"prod">>, maps:get(<<"database">>, Hd)),

    %% Assets
    {200, _, _} = http_req(put, Port, "/rpc/v1/assets/site-worker/static/app.js", [{"content-type", "application/javascript"}], <<"console.log(1);">>),
    {200, AHdrs, <<"console.log(1);">>} = http_req(get, Port, "/rpc/v1/assets/site-worker/static/app.js", [], <<>>),
    ?assertEqual("application/javascript", proplists:get_value("content-type", AHdrs)),

    %% Cron trigger dispatch
    Self = self(),
    {CronMockPid, CronMockPort} = start_callback_http(200, fun(Body) -> Self ! {cron_http, Body} end),
    try
        TargetUrl = iolist_to_binary(io_lib:format("http://127.0.0.1:~p/__workerd_cron", [CronMockPort])),
        {200, _, _} = http_json(post, Port, "/rpc/v1/cron/nightly-worker", #{
            <<"crons">> => [<<"*/5 * * * *">>],
            <<"target_url">> => TargetUrl
        }),
        {200, _, Trig} = http_json(post, Port, "/rpc/v1/cron/nightly-worker/trigger", #{<<"cron">> => <<"*/5 * * * *">>}),
        ?assertEqual(<<"ok">>, maps:get(<<"delivery">>, Trig)),
        receive
            {cron_http, CronBody} ->
                {ok, CJson} = workerd_rpc_config:json_decode(CronBody),
                ?assertEqual(<<"*/5 * * * *">>, maps:get(<<"cron">>, CJson))
        after 2000 ->
            error(cron_callback_not_received)
        end
    after
        CronMockPid ! stop
    end.

%%%===================================================================
%%% Helpers
%%%===================================================================

http_json(Method, Port, Path, BodyMap) ->
    {Headers, BodyBin} = case BodyMap of
        undefined -> {[], <<>>};
        M -> {[{"content-type", "application/json"}], workerd_rpc_config:json_encode(M)}
    end,
    {Status, RespHdrs, RespBin} = http_req(Method, Port, Path, Headers, BodyBin),
    {ok, Decoded} = workerd_rpc_config:json_decode(RespBin),
    {Status, RespHdrs, Decoded}.

http_req(Method, Port, Path, Headers, Body) ->
    Url = lists:flatten(io_lib:format("http://127.0.0.1:~p~s", [Port, Path])),
    Req = case Method of
        M when M =:= get; M =:= delete; M =:= head -> {Url, Headers};
        _ ->
            CT = proplists:get_value("content-type", Headers, "application/octet-stream"),
            {Url, Headers, CT, Body}
    end,
    {ok, {{_, Status, _}, RespHeaders, RespBody}} =
        httpc:request(Method, Req, [{timeout, 3000}], [{body_format, binary}]),
    {Status, RespHeaders, RespBody}.

start_callback_http(Status, OnBody) ->
    Parent = self(),
    Pid = spawn(fun() ->
        {ok, LSock} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}]),
        {ok, Port} = inet:port(LSock),
        Parent ! {cb_ready, self(), Port},
        cb_accept(LSock, Status, OnBody),
        gen_tcp:close(LSock)
    end),
    receive {cb_ready, Pid, Port} -> {Pid, Port} after 3000 -> error(cb_start_timeout) end.

cb_accept(LSock, Status, OnBody) ->
    receive
        stop -> ok
    after 0 ->
        case gen_tcp:accept(LSock, 50) of
            {ok, Sock} ->
                spawn(fun() -> cb_conn(Sock, Status, OnBody) end),
                cb_accept(LSock, Status, OnBody);
            {error, timeout} ->
                cb_accept(LSock, Status, OnBody);
            {error, _} ->
                ok
        end
    end.

cb_conn(Sock, Status, OnBody) ->
    case recv_http_body(Sock, <<>>) of
        {ok, Body} ->
            OnBody(Body),
            StatusBin = integer_to_binary(Status),
            Resp = <<"HTTP/1.1 ", StatusBin/binary, " OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}">>,
            _ = gen_tcp:send(Sock, Resp),
            gen_tcp:close(Sock);
        _ ->
            gen_tcp:close(Sock)
    end.

recv_http_body(Sock, Buf) ->
    case binary:split(Buf, <<"\r\n\r\n">>) of
        [HdrBlock, Rest] ->
            Lines = binary:split(HdrBlock, <<"\r\n">>, [global]),
            CL = lists:foldl(
                fun(L, Acc) ->
                    case binary:split(L, <<":">>) of
                        [K, V] ->
                            case string:lowercase(string:trim(K)) of
                                <<"content-length">> -> workerd_rpc_config:to_integer(V, Acc);
                                _ -> Acc
                            end;
                        _ -> Acc
                    end
                end,
                0,
                Lines
            ),
            read_exact(Sock, Rest, CL);
        [_] ->
            case gen_tcp:recv(Sock, 0, 2000) of
                {ok, Chunk} -> recv_http_body(Sock, <<Buf/binary, Chunk/binary>>);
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

wait_until(Fun, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    wait_until_loop(Fun, Deadline).

wait_until_loop(Fun, Deadline) ->
    case Fun() of
        true -> ok;
        false ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true -> error(wait_until_timeout);
                false -> timer:sleep(30), wait_until_loop(Fun, Deadline)
            end
    end.
