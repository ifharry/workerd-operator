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
             {"Hyperdrive, Assets & Cron trigger dispatch", fun() -> hyperdrive_assets_cron_test(Ctx) end},
             {"Capnpgen workerd native binding HTTP parity (all 12 binding surfaces)", fun() -> capnpgen_http_bindings_parity_test(Ctx) end}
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
%%% 8. Capnpgen Native Binding HTTP Parity (All 12 workerd Shim Surfaces)
%%%===================================================================

capnpgen_http_bindings_parity_test(#{http_port := Port}) ->
    %% 1. Native workerd KV ExternalServer root paths + expiration_ttl + list + delete
    KvHdrs = [{"x-kv-namespace", "capnp-kv"}, {"x-workerd-binding-namespace", "capnp-kv"}],
    {200, _, _} = http_req(put, Port, "/greeting?expiration_ttl=60", KvHdrs, <<"hello-capnp">>),
    {200, _, <<"hello-capnp">>} = http_req(get, Port, "/greeting", KvHdrs, <<>>),
    {200, _, KvListBin} = http_req(get, Port, "/?prefix=greet", KvHdrs, <<>>),
    {ok, KvListJson} = workerd_rpc_config:json_decode(KvListBin),
    ?assertEqual([#{<<"name">> => <<"greeting">>}], maps:get(<<"keys">>, KvListJson)),
    {200, _, _} = http_req(delete, Port, "/greeting", KvHdrs, <<>>),
    {404, _, _} = http_req(get, Port, "/greeting", KvHdrs, <<>>),

    %% 2. DOBindingShimJS exact payloads: single/multi put/get/delete, scheduled_time_ms alarm, GET /fetch
    DoBase = "/rpc/v1/do/CounterNS/name%3Aglobal",
    {200, _, _} = http_json(post, Port, DoBase ++ "/storage/put", #{<<"key">> => <<"k1">>, <<"value">> => 10}),
    {200, _, _} = http_json(post, Port, DoBase ++ "/storage/put", #{<<"key">> => #{<<"k2">> => 20, <<"k3">> => 30}}),
    {200, _, DoMultiGet} = http_json(post, Port, DoBase ++ "/storage/get", #{<<"key">> => [<<"k1">>, <<"k2">>]}),
    ?assertEqual(#{<<"k1">> => 10, <<"k2">> => 20}, maps:get(<<"values">>, DoMultiGet)),
    {200, _, DoDel} = http_json(post, Port, DoBase ++ "/storage/delete", #{<<"key">> => [<<"k2">>, <<"k3">>]}),
    ?assertEqual(2, maps:get(<<"deleted">>, DoDel)),
    %% Alarm set using DOBindingShimJS field name scheduled_time_ms
    AlarmTs = erlang:system_time(millisecond) + 60000,
    {200, _, AlarmSetRes} = http_json(post, Port, DoBase ++ "/storage/alarm", #{
        <<"action">> => <<"set">>,
        <<"scheduled_time_ms">> => AlarmTs
    }),
    ?assertEqual(AlarmTs, maps:get(<<"scheduled_ms">>, AlarmSetRes)),
    {200, _, AlarmGetRes} = http_json(post, Port, DoBase ++ "/storage/alarm", #{<<"action">> => <<"get">>}),
    ?assertEqual(AlarmTs, maps:get(<<"scheduled_ms">>, AlarmGetRes)),
    {200, _, _} = http_json(post, Port, DoBase ++ "/storage/alarm", #{<<"action">> => <<"delete">>}),
    %% DO stub.fetch forwards GET requests (not just POST)
    {200, _, DoGetFetchBin} = http_req(get, Port, DoBase ++ "/fetch", [{"x-do-namespace", "CounterNS"}, {"x-do-id", "name:global"}], <<>>),
    {ok, DoGetFetch} = workerd_rpc_config:json_decode(DoGetFetchBin),
    ?assertEqual(true, maps:get(<<"ok">>, DoGetFetch)),
    ?assertEqual(<<"GET">>, maps:get(<<"method">>, maps:get(<<"result">>, DoGetFetch))),

    %% 3. R2BindingShimJS exact headers (x-r2-custom-metadata JSON + cache-control on GET & HEAD + encoded slash key)
    R2Custom = workerd_rpc_config:json_encode(#{<<"owner">> => <<"edge">>, <<"tier">> => <<"gold">>}),
    R2PutHdrs = [
        {"content-type", "text/plain; charset=utf-8"},
        {"cache-control", "public, max-age=300"},
        {"x-r2-custom-metadata", binary_to_list(R2Custom)}
    ],
    {200, _, _} = http_req(put, Port, "/rpc/v1/r2/capnp-bkt/objects/dir%2Fdoc.txt", R2PutHdrs, <<"r2-shim-ok">>),
    {200, R2GetHdrs, <<"r2-shim-ok">>} = http_req(get, Port, "/rpc/v1/r2/capnp-bkt/objects/dir%2Fdoc.txt", [], <<>>),
    ?assertEqual("public, max-age=300", proplists:get_value("cache-control", R2GetHdrs)),
    {ok, DecMeta} = workerd_rpc_config:json_decode(list_to_binary(proplists:get_value("x-r2-custom-metadata", R2GetHdrs))),
    ?assertEqual(<<"edge">>, maps:get(<<"owner">>, DecMeta)),
    ?assertEqual(<<"gold">>, maps:get(<<"tier">>, DecMeta)),
    ?assertNotEqual(undefined, proplists:get_value("x-r2-etag", R2GetHdrs)),
    {200, R2HeadHdrs, <<>>} = http_req(head, Port, "/rpc/v1/r2/capnp-bkt/objects/dir%2Fdoc.txt", [], <<>>),
    ?assertNotEqual(undefined, proplists:get_value("x-r2-custom-metadata", R2HeadHdrs)),
    ?assertEqual("10", proplists:get_value("content-length", R2HeadHdrs)),
    {200, _, R2List} = http_json(get, Port, "/rpc/v1/r2/capnp-bkt/objects?prefix=dir/&delimiter=/", undefined),
    ?assertEqual(1, length(maps:get(<<"objects">>, R2List))),

    %% 4. D1BindingShimJS (/query, /batch, /exec)
    {200, _, _} = http_json(post, Port, "/rpc/v1/d1/capnp-db/exec", #{
        <<"sql">> => <<"CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, label TEXT)">>
    }),
    {200, _, D1Batch} = http_json(post, Port, "/rpc/v1/d1/capnp-db/batch", #{
        <<"statements">> => [
            #{<<"sql">> => <<"INSERT INTO items (label) VALUES (?)">>, <<"params">> => [<<"alpha">>]},
            #{<<"sql">> => <<"SELECT label FROM items WHERE label = ?">>, <<"params">> => [<<"alpha">>]}
        ]
    }),
    ?assertEqual(true, maps:get(<<"success">>, D1Batch)),
    [_, SelRes] = maps:get(<<"results">>, D1Batch),
    ?assertEqual([#{<<"label">> => <<"alpha">>}], maps:get(<<"results">>, SelRes)),

    %% 5. Native workerd Queue ExternalServer (/message & /batch with SendMetadata)
    QHdrs = [{"x-queue-name", "capnp-jobs"}, {"x-msg-fmt", "json"}, {"x-msg-delay-secs", "0"}],
    {200, _, QSingleBin} = http_req(post, Port, "/message", QHdrs, <<"{\"job\":\"thumb\"}">>),
    {ok, QSingle} = workerd_rpc_config:json_decode(QSingleBin),
    Metrics1 = maps:get(<<"metrics">>, maps:get(<<"metadata">>, QSingle)),
    ?assert(maps:get(<<"backlogCount">>, Metrics1) >= 1),
    ?assert(maps:get(<<"backlogBytes">>, Metrics1) > 0),
    ?assertEqual(0, maps:get(<<"oldestMessageTimestamp">>, Metrics1)),
    {200, _, QBatchBin} = http_req(post, Port, "/batch", QHdrs, <<"{\"messages\":[{\"body\":{\"n\":1}},{\"body\":{\"n\":2}}]}">>),
    {ok, QBatch} = workerd_rpc_config:json_decode(QBatchBin),
    ?assertEqual(2, maps:get(<<"accepted">>, QBatch)),

    %% 6. AnalyticsBindingShimJS
    {200, _, AeRes} = http_json(post, Port, "/rpc/v1/analytics/capnp-ae/write", #{
        <<"worker">> => <<"showcase">>,
        <<"namespace">> => <<"default">>,
        <<"dataset">> => <<"capnp-ae">>,
        <<"blobs">> => [<<"ok">>],
        <<"doubles">> => [1.0],
        <<"indexes">> => [<<"us-east-1">>],
        <<"timestamp_ms">> => erlang:system_time(millisecond)
    }),
    ?assertEqual(true, maps:get(<<"written">>, AeRes)),

    %% 7. RateLimitBindingShimJS
    {200, _, RlRes} = http_json(post, Port, "/rpc/v1/ratelimit/capnp-rl/check", #{
        <<"key">> => <<"ip-1">>,
        <<"limit">> => 2,
        <<"period">> => 60,
        <<"worker">> => <<"showcase">>,
        <<"namespace">> => <<"default">>
    }),
    ?assertEqual(true, maps:get(<<"success">>, maps:get(<<"result">>, RlRes))),
    ?assert(maps:get(<<"reset_at_ms">>, maps:get(<<"result">>, RlRes)) > 0),

    %% 8. Hyperdrive CRUD + list
    {200, _, _} = http_json(put, Port, "/rpc/v1/hyperdrive/capnp-hd", #{
        <<"connectionString">> => <<"postgres://u:p@db.local:5432/app">>
    }),
    {200, _, HdList} = http_json(get, Port, "/rpc/v1/hyperdrive", undefined),
    ?assert(length(maps:get(<<"hyperdrives">>, HdList)) >= 1),
    {200, _, _} = http_json(delete, Port, "/rpc/v1/hyperdrive/capnp-hd", undefined),

    %% 9. AssetsBindingShimJS (PUT, GET, HEAD, and root "/" -> index.html fallback)
    {200, _, _} = http_req(put, Port, "/rpc/v1/assets/capnp-site/index.html", [{"content-type", "text/html"}], <<"<h1>ok</h1>">>),
    {200, AssetHeadHdrs, <<>>} = http_req(head, Port, "/rpc/v1/assets/capnp-site/index.html", [], <<>>),
    ?assertEqual("text/html", proplists:get_value("content-type", AssetHeadHdrs)),
    ?assertEqual("11", proplists:get_value("content-length", AssetHeadHdrs)),
    {200, _, <<"<h1>ok</h1>">>} = http_req(get, Port, "/rpc/v1/assets/capnp-site/", [], <<>>),

    %% 10. Cron upsert, list, delete
    {200, _, _} = http_json(post, Port, "/rpc/v1/cron/capnp-cron-w", #{<<"crons">> => [<<"0 * * * *">>]}),
    {200, _, CronDel} = http_json(delete, Port, "/rpc/v1/cron/capnp-cron-w", undefined),
    ?assertEqual(true, maps:get(<<"deleted">>, CronDel)),

    %% 11. RPCBindingShimJS (POST /rpc/v1/binding/invoke with x-worker-name, x-binding-type, x-binding-name)
    BindBody = workerd_rpc_config:json_encode(#{
        <<"worker">> => <<"showcase">>,
        <<"namespace">> => <<"default">>,
        <<"binding_type">> => <<"custom_echo">>,
        <<"binding_name">> => <<"ECHO">>,
        <<"config">> => #{<<"prefix">> => <<"capnp:">>},
        <<"method">> => <<"ping">>,
        <<"args">> => [<<"world">>]
    }),
    BindHdrs = [
        {"content-type", "application/json"},
        {"x-worker-name", "showcase"},
        {"x-binding-type", "custom_echo"},
        {"x-binding-name", "ECHO"}
    ],
    {200, _, BindBin} = http_req(post, Port, "/rpc/v1/binding/invoke", BindHdrs, BindBody),
    {ok, BindJson} = workerd_rpc_config:json_decode(BindBin),
    ?assertEqual(true, maps:get(<<"ok">>, BindJson)),
    ?assertEqual(true, maps:get(<<"pong">>, maps:get(<<"result">>, BindJson))),

    %% 12. TailWorkerJS (POST /rpc/v1/tail with x-worker-name header)
    TailBody = workerd_rpc_config:json_encode(#{
        <<"worker">> => <<"capnp-tail-w">>,
        <<"namespace">> => <<"default">>,
        <<"events">> => [#{<<"outcome">> => <<"ok">>, <<"logs">> => [<<"hello">>]}]
    }),
    {200, _, TailBin} = http_req(post, Port, "/rpc/v1/tail", [{"content-type", "application/json"}, {"x-worker-name", "capnp-tail-w"}], TailBody),
    {ok, TailJson} = workerd_rpc_config:json_decode(TailBin),
    ?assertEqual(1, maps:get(<<"accepted">>, TailJson)),
    {200, _, TailHist} = http_json(get, Port, "/rpc/v1/tail/history/capnp-tail-w?limit=5", undefined),
    ?assertEqual(1, length(maps:get(<<"events">>, TailHist))).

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
