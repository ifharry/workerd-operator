-module(workerd_rpc_storage_backends_tests).
-include_lib("eunit/include/eunit.hrl").

sigv4_signing_and_xml_unit_test() ->
    Signed = workerd_rpc_s3:sign_headers(
        <<"PUT">>,
        <<"http://127.0.0.1:9000/my-bucket/docs/hello.txt">>,
        [{<<"content-type">>, <<"text/plain">>}],
        <<"hello sigv4">>,
        <<"us-east-1">>,
        <<"AKIAIOSFODNN7EXAMPLE">>,
        <<"wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY">>,
        {{2026, 12, 8}, {18, 0, 0}}
    ),
    Auth = proplists:get_value(<<"authorization">>, Signed),
    AmzDate = proplists:get_value(<<"x-amz-date">>, Signed),
    Sha = proplists:get_value(<<"x-amz-content-sha256">>, Signed),
    ?assertEqual(<<"20261208T180000Z">>, AmzDate),
    ?assertEqual(64, byte_size(Sha)),
    ?assertNotEqual(nomatch, binary:match(Auth, <<"AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20261208/us-east-1/s3/aws4_request">>)),
    ?assertNotEqual(nomatch, binary:match(Auth, <<"Signature=">>)),

    Xml = <<"<ListBucketResult>"
            "<IsTruncated>false</IsTruncated>"
            "<Contents><Key>pfx/a.txt</Key><Size>5</Size><ETag>\"abc123\"</ETag></Contents>"
            "<CommonPrefixes><Prefix>pfx/sub/</Prefix></CommonPrefixes>"
            "</ListBucketResult>">>,
    Parsed = workerd_rpc_s3:parse_list_xml(Xml, <<"pfx/">>),
    ?assertEqual(false, maps:get(<<"truncated">>, Parsed)),
    ?assertEqual([<<"sub/">>], maps:get(<<"delimited_prefixes">>, Parsed)),
    [Obj] = maps:get(<<"objects">>, Parsed),
    ?assertEqual(<<"a.txt">>, maps:get(<<"key">>, Obj)),
    ?assertEqual(5, maps:get(<<"size">>, Obj)),
    ?assertEqual(<<"abc123">>, maps:get(<<"etag">>, Obj)).

storage_backends_test_() ->
    {setup,
     fun() ->
         _ = application:load(workerd_rpc),
         application:set_env(workerd_rpc, tcp_port, 0),
         application:set_env(workerd_rpc, http_port, 0),
         application:set_env(workerd_rpc, auth_token, <<>>),
         application:set_env(workerd_rpc, federation_peers, []),
         application:set_env(workerd_rpc, r2_require_backing_bucket, false),
         application:set_env(workerd_rpc, kv_backend, <<"ets">>),
         {ok, _} = application:ensure_all_started(workerd_rpc),
         #{
             tcp_port => workerd_rpc_tcp:port(),
             http_port => workerd_rpc_http:port()
         }
     end,
     fun(_Ctx) ->
         application:set_env(workerd_rpc, r2_require_backing_bucket, false),
         application:set_env(workerd_rpc, kv_backend, <<"ets">>),
         application:set_env(workerd_rpc, kv_redis_url, <<>>),
         application:stop(workerd_rpc)
     end,
     fun(Ctx) ->
         [
             {"Storage backends status & Queue SendMetadata", fun() -> status_and_queue_metadata_test(Ctx) end},
             {"R2 require backing bucket enforcement", fun() -> r2_require_backing_test(Ctx) end},
             {"R2 S3 SigV4 backend against mock S3 server", fun() -> r2_s3_mock_backend_test(Ctx) end},
             {"R2 Filesystem (PVC) backend", fun() -> r2_filesystem_backend_test(Ctx) end},
             {"KV on Redis RESP2 backend with reload on cache miss", fun() -> kv_redis_backend_test(Ctx) end}
         ]
     end}.

status_and_queue_metadata_test(#{http_port := Port}) ->
    {200, _, SbJson} = http_json(get, Port, "/rpc/v1/storage/backends", undefined),
    SB = maps:get(<<"storage_backends">>, SbJson),
    ?assertEqual(<<"ets">>, maps:get(<<"backend">>, maps:get(<<"kv">>, SB))),
    ?assert(maps:is_key(<<"r2">>, SB)),
    ?assert(maps:is_key(<<"d1">>, SB)),

    %% Verify Queue SendMetadata matches cloudflare/workerd requirement (#53)
    {200, _, QRespBin} = http_req(
        post, Port, "/message",
        [{"content-type", "application/json"}, {"x-queue-name", "workerd-q"}],
        <<"{\"hello\":\"queue\"}">>
    ),
    {ok, QResp} = workerd_rpc_config:json_decode(QRespBin),
    Metrics = maps:get(<<"metrics">>, maps:get(<<"metadata">>, QResp)),
    ?assert(maps:get(<<"backlogCount">>, Metrics) >= 1),
    ?assert(is_integer(maps:get(<<"backlogBytes">>, Metrics))),
    ?assertEqual(0, maps:get(<<"oldestMessageTimestamp">>, Metrics)).

r2_require_backing_test(#{http_port := Port}) ->
    application:set_env(workerd_rpc, r2_require_backing_bucket, true),
    try
        {412, _, ErrBin} = http_req(put, Port, "/rpc/v1/r2/unconfigured-bkt/objects/a.txt", [], <<"hi">>),
        {ok, ErrJson} = workerd_rpc_config:json_decode(ErrBin),
        Err = maps:get(<<"error">>, ErrJson),
        ?assertEqual(<<"r2_backing_required">>, maps:get(<<"code">>, Err)),
        ?assertNotEqual(nomatch, binary:match(
            maps:get(<<"message">>, Err),
            <<"R2 bucket 'unconfigured-bkt' has no backing bucket configured">>
        ))
    after
        application:set_env(workerd_rpc, r2_require_backing_bucket, false)
    end.

r2_s3_mock_backend_test(#{http_port := Port}) ->
    {S3Pid, S3Port} = start_mock_s3(),
    application:set_env(workerd_rpc, r2_require_backing_bucket, true),
    try
        Endpoint = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [S3Port])),
        {200, _, CfgRes} = http_json(post, Port, "/rpc/v1/r2/corp-r2/backing", #{
            <<"provider">> => <<"s3">>,
            <<"endpoint">> => Endpoint,
            <<"region">> => <<"us-east-1">>,
            <<"backing_bucket">> => <<"real-s3-bucket">>,
            <<"prefix">> => <<"tenant1/">>,
            <<"access_key_id">> => <<"AKIA_TEST">>,
            <<"secret_access_key">> => <<"SECRET_TEST_KEY">>
        }),
        ?assertEqual(true, maps:get(<<"configured">>, CfgRes)),
        ?assertEqual(<<"s3">>, maps:get(<<"provider">>, CfgRes)),

        %% Backing GET redacts secret_access_key
        {200, _, GetBacking} = http_json(get, Port, "/rpc/v1/r2/corp-r2/backing", undefined),
        BackingObj = maps:get(<<"backing">>, GetBacking),
        ?assertEqual(false, maps:is_key(<<"secret_access_key">>, BackingObj)),
        ?assertEqual(true, maps:get(<<"has_credentials">>, BackingObj)),

        %% PUT, GET, HEAD, LIST, DELETE flow through SigV4-verified mock S3!
        {200, _, _} = http_req(put, Port, "/rpc/v1/r2/corp-r2/objects/hello.txt", [{"content-type", "text/plain"}, {"x-r2-meta-env", "prod"}], <<"from-s3">>),
        {200, _, <<"from-s3">>} = http_req(get, Port, "/rpc/v1/r2/corp-r2/objects/hello.txt", [], <<>>),
        {200, HeadHdrs, <<>>} = http_req(head, Port, "/rpc/v1/r2/corp-r2/objects/hello.txt", [], <<>>),
        ?assertEqual("7", proplists:get_value("content-length", HeadHdrs)),
        {200, _, ListJson} = http_json(get, Port, "/rpc/v1/r2/corp-r2/objects", undefined),
        [ListedObj] = maps:get(<<"objects">>, ListJson),
        ?assertEqual(<<"hello.txt">>, maps:get(<<"key">>, ListedObj)),
        {200, _, _} = http_req(delete, Port, "/rpc/v1/r2/corp-r2/objects/hello.txt", [], <<>>),
        {404, _, _} = http_req(get, Port, "/rpc/v1/r2/corp-r2/objects/hello.txt", [], <<>>)
    after
        S3Pid ! stop,
        application:set_env(workerd_rpc, r2_require_backing_bucket, false)
    end.

r2_filesystem_backend_test(#{http_port := Port}) ->
    TmpDir = iolist_to_binary(io_lib:format("/tmp/workerd-r2-fs-test-~p", [erlang:unique_integer([positive])])),
    application:set_env(workerd_rpc, r2_require_backing_bucket, true),
    try
        {200, _, _} = http_json(post, Port, "/rpc/v1/r2/pvc-bucket/backing", #{
            <<"provider">> => <<"filesystem">>,
            <<"path">> => TmpDir
        }),
        {200, _, _} = http_req(put, Port, "/rpc/v1/r2/pvc-bucket/objects/dir/file.txt", [{"content-type", "text/plain"}], <<"persisted-on-disk">>),
        ?assert(filelib:is_regular(filename:join(binary_to_list(TmpDir), "dir/file.txt"))),
        {200, _, <<"persisted-on-disk">>} = http_req(get, Port, "/rpc/v1/r2/pvc-bucket/objects/dir/file.txt", [], <<>>),
        {200, _, ListJson} = http_json(get, Port, "/rpc/v1/r2/pvc-bucket/objects?delimiter=/", undefined),
        ?assertEqual([<<"dir/">>], maps:get(<<"delimited_prefixes">>, ListJson)),
        {200, _, _} = http_req(delete, Port, "/rpc/v1/r2/pvc-bucket/objects/dir/file.txt", [], <<>>),
        {404, _, _} = http_req(get, Port, "/rpc/v1/r2/pvc-bucket/objects/dir/file.txt", [], <<>>)
    after
        application:set_env(workerd_rpc, r2_require_backing_bucket, false),
        _ = file:del_dir_r(binary_to_list(TmpDir))
    end.

kv_redis_backend_test(_Ctx) ->
    {RedisPid, RedisPort} = start_mock_redis(),
    RedisUrl = iolist_to_binary(io_lib:format("redis://127.0.0.1:~p", [RedisPort])),
    application:set_env(workerd_rpc, kv_backend, <<"redis">>),
    application:set_env(workerd_rpc, kv_redis_url, RedisUrl),
    try
        ok = workerd_rpc_registry:kv_put(<<"redis-ns">>, <<"k1">>, <<"persisted-in-redis">>),
        ?assertEqual({ok, <<"persisted-in-redis">>}, workerd_rpc_registry:kv_get(<<"redis-ns">>, <<"k1">>)),
        %% Verify value was actually written to mock Redis under workerd:kv:redis-ns:k1
        {ok, RawRedisVal} = workerd_rpc_provider_redis:exec_command(RedisUrl, [<<"GET">>, <<"workerd:kv:redis-ns:k1">>]),
        ?assert(is_binary(RawRedisVal)),
        %% Write another key directly into Redis as HLC wire entry (simulating cache miss after restart)
        Wire = workerd_rpc_config:json_encode(#{
            <<"namespace">> => <<"redis-ns">>,
            <<"key">> => <<"from-redis-restart">>,
            <<"encoding">> => <<"binary">>,
            <<"value_b64">> => base64:encode(<<"rehydrated">>),
            <<"deleted">> => false,
            <<"expires_at_ms">> => null,
            <<"hlc">> => #{<<"wall_ms">> => erlang:system_time(millisecond), <<"logical">> => 0, <<"pop_id">> => <<"pop-a">>}
        }),
        {ok, <<"OK">>} = workerd_rpc_provider_redis:exec_command(RedisUrl, [<<"SET">>, <<"workerd:kv:redis-ns:from-redis-restart">>, Wire]),
        ?assertEqual({ok, <<"rehydrated">>}, workerd_rpc_registry:kv_get(<<"redis-ns">>, <<"from-redis-restart">>))
    after
        RedisPid ! stop,
        application:set_env(workerd_rpc, kv_backend, <<"ets">>),
        application:set_env(workerd_rpc, kv_redis_url, <<>>)
    end.

%%%===================================================================
%%% Helpers & In-Process Mock S3 / Redis Servers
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

start_mock_s3() ->
    Parent = self(),
    Pid = spawn(fun() ->
        Tab = ets:new(mock_s3_store, [set, public]),
        {ok, LSock} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}]),
        {ok, Port} = inet:port(LSock),
        Parent ! {mock_s3_ready, self(), Port},
        mock_s3_accept(LSock, Tab),
        gen_tcp:close(LSock),
        ets:delete(Tab)
    end),
    receive {mock_s3_ready, Pid, Port} -> {Pid, Port} after 3000 -> error(mock_s3_timeout) end.

mock_s3_accept(LSock, Tab) ->
    receive
        stop -> ok
    after 0 ->
        case gen_tcp:accept(LSock, 50) of
            {ok, Sock} ->
                spawn(fun() -> mock_s3_conn(Sock, Tab) end),
                mock_s3_accept(LSock, Tab);
            {error, timeout} ->
                mock_s3_accept(LSock, Tab);
            {error, _} ->
                ok
        end
    end.

mock_s3_conn(Sock, Tab) ->
    case recv_http_req(Sock, <<>>) of
        {ok, Method, Path, Query, Headers, Body} ->
            %% Verify SigV4 Authorization header is present on every S3 call!
            Auth = maps:get(<<"authorization">>, Headers, <<>>),
            case binary:match(Auth, <<"AWS4-HMAC-SHA256">>) of
                nomatch ->
                    send_raw(Sock, 403, [], <<"Missing SigV4">>);
                _ ->
                    handle_mock_s3(Sock, Tab, Method, Path, Query, Body)
            end,
            gen_tcp:close(Sock);
        _ ->
            gen_tcp:close(Sock)
    end.

handle_mock_s3(Sock, Tab, <<"PUT">>, Path, _Query, Body) ->
    ets:insert(Tab, {Path, Body}),
    send_raw(Sock, 200, [{<<"ETag">>, <<"\"mock-etag\"">>}], <<>>);
handle_mock_s3(Sock, Tab, <<"GET">>, Path, Query, _Body) ->
    case binary:match(Query, <<"list-type=2">>) of
        nomatch ->
            case ets:lookup(Tab, Path) of
                [{_, Body}] -> send_raw(Sock, 200, [{<<"ETag">>, <<"\"mock-etag\"">>}], Body);
                [] -> send_raw(Sock, 404, [], <<"NotFound">>)
            end;
        _ ->
            BucketPrefix = <<Path/binary, "/">>,
            BLen = byte_size(BucketPrefix),
            Entries = [
                begin
                    RelKey = binary:part(P, BLen, byte_size(P) - BLen),
                    <<"<Contents><Key>", RelKey/binary, "</Key><Size>", (integer_to_binary(byte_size(B)))/binary, "</Size><ETag>\"mock-etag\"</ETag></Contents>">>
                end
                || {P, B} <- ets:tab2list(Tab),
                byte_size(P) > BLen,
                binary:part(P, 0, BLen) =:= BucketPrefix
            ],
            Xml = iolist_to_binary([<<"<ListBucketResult><IsTruncated>false</IsTruncated>">>, Entries, <<"</ListBucketResult>">>]),
            send_raw(Sock, 200, [{<<"Content-Type">>, <<"application/xml">>}], Xml)
    end;
handle_mock_s3(Sock, Tab, <<"HEAD">>, Path, _Query, _Body) ->
    case ets:lookup(Tab, Path) of
        [{_, Body}] ->
            Resp = iolist_to_binary([
                <<"HTTP/1.1 200 OK\r\nContent-Length: ">>, integer_to_binary(byte_size(Body)),
                <<"\r\nETag: \"mock-etag\"\r\nConnection: close\r\n\r\n">>
            ]),
            _ = gen_tcp:send(Sock, Resp);
        [] ->
            send_raw(Sock, 404, [], <<>>)
    end;
handle_mock_s3(Sock, Tab, <<"DELETE">>, Path, _Query, _Body) ->
    ets:delete(Tab, Path),
    send_raw(Sock, 204, [], <<>>).

send_raw(Sock, Status, Hdrs, Body) ->
    HBin = [[K, <<": ">>, V, <<"\r\n">>] || {K, V} <- Hdrs],
    Resp = [
        <<"HTTP/1.1 ">>, integer_to_binary(Status), <<" OK\r\n">>,
        HBin,
        <<"Content-Length: ">>, integer_to_binary(byte_size(Body)), <<"\r\nConnection: close\r\n\r\n">>,
        Body
    ],
    _ = gen_tcp:send(Sock, Resp).

recv_http_req(Sock, Buf) ->
    case binary:split(Buf, <<"\r\n\r\n">>) of
        [HdrBlock, Rest] ->
            [ReqLine | HdrLines] = binary:split(HdrBlock, <<"\r\n">>, [global]),
            [Method, Target, _] = binary:split(ReqLine, <<" ">>, [global]),
            {Path, Query} = case binary:split(Target, <<"?">>) of
                [P, Q] -> {P, Q};
                [P] -> {P, <<>>}
            end,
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
            case read_exact(Sock, Rest, CL) of
                {ok, Body} -> {ok, Method, Path, Query, Headers, Body};
                Err -> Err
            end;
        [_] ->
            case gen_tcp:recv(Sock, 0, 2000) of
                {ok, Chunk} -> recv_http_req(Sock, <<Buf/binary, Chunk/binary>>);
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

start_mock_redis() ->
    Parent = self(),
    Pid = spawn(fun() ->
        Tab = ets:new(mock_redis_kv_store, [set, public]),
        {ok, LSock} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}]),
        {ok, Port} = inet:port(LSock),
        Parent ! {mock_redis_ready, self(), Port},
        mock_redis_accept(LSock, Tab),
        gen_tcp:close(LSock),
        ets:delete(Tab)
    end),
    receive {mock_redis_ready, Pid, Port} -> {Pid, Port} after 3000 -> error(mock_redis_timeout) end.

mock_redis_accept(LSock, Tab) ->
    receive
        stop -> ok
    after 0 ->
        case gen_tcp:accept(LSock, 50) of
            {ok, Sock} ->
                spawn(fun() -> mock_redis_conn(Sock, <<>>, Tab) end),
                mock_redis_accept(LSock, Tab);
            {error, timeout} ->
                mock_redis_accept(LSock, Tab);
            {error, _} ->
                ok
        end
    end.

mock_redis_conn(Sock, Buf, Tab) ->
    case parse_resp_array(Sock, Buf) of
        {ok, [<<"SET">>, K, V | _], Rest} ->
            ets:insert(Tab, {K, V}),
            _ = gen_tcp:send(Sock, <<"+OK\r\n">>),
            mock_redis_conn(Sock, Rest, Tab);
        {ok, [<<"GET">>, K], Rest} ->
            Reply = case ets:lookup(Tab, K) of
                [{_, V}] -> <<"$", (integer_to_binary(byte_size(V)))/binary, "\r\n", V/binary, "\r\n">>;
                [] -> <<"$-1\r\n">>
            end,
            _ = gen_tcp:send(Sock, Reply),
            mock_redis_conn(Sock, Rest, Tab);
        {ok, _, Rest} ->
            _ = gen_tcp:send(Sock, <<"+OK\r\n">>),
            mock_redis_conn(Sock, Rest, Tab);
        {error, _} ->
            gen_tcp:close(Sock)
    end.

parse_resp_array(Sock, Buf) ->
    case read_crlf(Sock, Buf) of
        {ok, <<"*", CountBin/binary>>, Rest} ->
            read_bulk_items(Sock, Rest, binary_to_integer(CountBin), []);
        Err -> Err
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
                Err -> Err
            end;
        Err -> Err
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
