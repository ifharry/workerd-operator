-module(workerd_binding_analytics_sql_tests).
-include_lib("eunit/include/eunit.hrl").

analytics_sql_test_() ->
    {setup,
     fun() ->
         clear_env(),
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
         clear_env(),
         application:stop(workerd_rpc)
     end,
     fun(Ctx) ->
         [
             {"Auto-discovery, metadata & live downstream_configured status",
              fun() -> test_autodiscovery_and_info(Ctx) end},
             {"HTTP 412 downstream_not_configured when ClickHouse URL unset",
              fun() -> test_unconfigured_returns_412(Ctx) end},
             {"HTTP 403 binding_disabled when BINDING_ANALYTICS_SQL_ENABLED=false",
              fun() -> test_disabled_returns_403(Ctx) end},
             {"Real ClickHouse HTTP query with named & positional params and headers",
              fun() -> test_clickhouse_query_and_params(Ctx) end},
             {"ClickHouse Basic auth mode, exec DDL/summary, datasets & error handling",
              fun() -> test_clickhouse_exec_datasets_auth_and_errors(Ctx) end},
             {"BINDINGS_CONFIG_JSON fallback & validation errors",
              fun() -> test_bindings_config_json_and_validation(Ctx) end}
         ]
     end}.

%%%===================================================================
%%% 1. Auto-Discovery & Metadata
%%%===================================================================

test_autodiscovery_and_info(_Ctx) ->
    clear_env(),
    {ok, Entry} = workerd_native_bindings:get_binding(<<"analytics_sql">>),
    ?assertEqual(<<"analytics_sql">>, maps:get(<<"key">>, Entry)),
    ?assertEqual(true, maps:get(<<"implemented">>, Entry)),
    ?assertEqual(true, maps:get(<<"requires_downstream">>, Entry)),
    ?assertEqual(false, maps:get(<<"downstream_configured">>, Entry)),
    ?assertEqual(<<"clickhouse">>, maps:get(<<"downstream_provider">>, Entry)),
    ?assertEqual(<<"clickhouse">>, maps:get(<<"backend">>, Entry)),
    ?assertEqual(0, maps:get(<<"resource_count">>, Entry)),
    Hint = maps:get(<<"downstream_hint">>, Entry),
    ?assertNotEqual(nomatch, binary:match(Hint, <<"BINDING_ANALYTICS_SQL_CLICKHOUSE_URL">>)),

    %% Alias lookup via wrangler_type "analytics"
    {ok, AliasEntry} = workerd_native_bindings:get_binding(<<"analytics">>),
    ?assertEqual(<<"analytics_sql">>, maps:get(<<"key">>, AliasEntry)),

    %% Live reflection when ClickHouse URL is configured
    true = os:putenv("BINDING_ANALYTICS_SQL_CLICKHOUSE_URL", "http://127.0.0.1:8123"),
    try
        {ok, EntryConf} = workerd_native_bindings:get_binding(<<"analytics_sql">>),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, EntryConf)),
        ?assertEqual(1, maps:get(<<"resource_count">>, EntryConf))
    after
        clear_env()
    end.

%%%===================================================================
%%% 2. Unconfigured Downstream Guard (HTTP 412)
%%%===================================================================

test_unconfigured_returns_412(#{http_port := HttpPort}) ->
    clear_env(),
    %% Direct invoke returns downstream_not_configured
    ?assertMatch(
        {error, <<"downstream_not_configured">>, _},
        workerd_native_bindings:invoke(<<"analytics_sql">>, <<"query">>, #{<<"query">> => <<"SELECT 1">>}, #{})
    ),

    %% HTTP POST /rpc/v1/native/analytics_sql/query -> 412
    {412, QResp} = http_json(post, HttpPort, "/rpc/v1/native/analytics_sql/query",
        #{<<"query">> => <<"SELECT 1">>}),
    ?assertEqual(false, maps:get(<<"ok">>, QResp)),
    ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, QResp))),

    %% HTTP POST /rpc/v1/native/analytics_sql/exec -> 412
    {412, EResp} = http_json(post, HttpPort, "/rpc/v1/native/analytics_sql/exec",
        #{<<"sql">> => <<"CREATE TABLE t (x UInt64) ENGINE = Memory">>}),
    ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, EResp))),

    %% HTTP POST /rpc/v1/native/analytics_sql/datasets -> 412
    {412, DResp} = http_json(post, HttpPort, "/rpc/v1/native/analytics_sql/datasets", #{}),
    ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, DResp))).

%%%===================================================================
%%% 3. Feature Toggle Guard (HTTP 403)
%%%===================================================================

test_disabled_returns_403(#{http_port := HttpPort}) ->
    clear_env(),
    true = os:putenv("BINDING_ANALYTICS_SQL_ENABLED", "false"),
    try
        {403, Resp} = http_json(post, HttpPort, "/rpc/v1/native/analytics_sql/query",
            #{<<"query">> => <<"SELECT 1">>}),
        ?assertEqual(false, maps:get(<<"ok">>, Resp)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, Resp)))
    after
        clear_env()
    end.

%%%===================================================================
%%% 4. Real ClickHouse HTTP Query & Parameterized Queries
%%%===================================================================

test_clickhouse_query_and_params(#{http_port := HttpPort}) ->
    clear_env(),
    Self = self(),
    Handler = fun(Req) ->
        Self ! {ch_req, Req},
        RespJson = workerd_rpc_config:json_encode(#{
            <<"meta">> => [
                #{<<"name">> => <<"region">>, <<"type">> => <<"String">>},
                #{<<"name">> => <<"requests">>, <<"type">> => <<"UInt64">>}
            ],
            <<"data">> => [
                #{<<"region">> => <<"us-east">>, <<"requests">> => 4200}
            ],
            <<"rows">> => 1,
            <<"rows_before_limit_at_least">> => 15,
            <<"statistics">> => #{
                <<"elapsed">> => 0.0042,
                <<"rows_read">> => 15000,
                <<"bytes_read">> => 245760
            }
        }),
        {200, [{"X-ClickHouse-Query-Id", "qid-analytics-001"}, {"Content-Type", "application/json"}], RespJson}
    end,
    {MockPid, MockPort} = start_mock_clickhouse(Handler),
    try
        MockUrl = lists:flatten(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        true = os:putenv("BINDING_ANALYTICS_SQL_CLICKHOUSE_URL", MockUrl),
        true = os:putenv("BINDING_ANALYTICS_SQL_DATABASE", "analytics_prod"),
        true = os:putenv("BINDING_ANALYTICS_SQL_USER", "analyst"),
        true = os:putenv("BINDING_ANALYTICS_SQL_PASSWORD", "s3cr3t-ch-key"),

        Sql = <<"SELECT region, count() AS requests FROM http_logs WHERE region = {region:String} AND status >= {min_status:UInt16} GROUP BY region">>,
        {200, Resp} = http_json(post, HttpPort, "/rpc/v1/native/analytics_sql/query", #{
            <<"query">> => Sql,
            <<"params">> => #{<<"region">> => <<"us-east">>, <<"min_status">> => 200},
            <<"settings">> => #{<<"max_execution_time">> => 30}
        }),
        ?assertEqual(true, maps:get(<<"ok">>, Resp)),
        Result = maps:get(<<"result">>, Resp),
        ?assertEqual(1, maps:get(<<"rows">>, Result)),
        ?assertEqual(15, maps:get(<<"rows_before_limit_at_least">>, Result)),
        ?assertEqual(<<"qid-analytics-001">>, maps:get(<<"query_id">>, Result)),
        ?assertEqual([#{<<"region">> => <<"us-east">>, <<"requests">> => 4200}], maps:get(<<"data">>, Result)),
        ?assertEqual(2, length(maps:get(<<"meta">>, Result))),
        ?assertEqual(15000, maps:get(<<"rows_read">>, maps:get(<<"statistics">>, Result))),

        %% Assert the exact HTTP wire request sent to ClickHouse
        Captured = receive {ch_req, R} -> R after 2000 -> error(no_clickhouse_request) end,
        ?assertEqual(<<"POST">>, maps:get(method, Captured)),
        ?assertEqual(Sql, maps:get(body, Captured)),
        Qs = maps:get(query, Captured),
        ?assertEqual(<<"analytics_prod">>, maps:get(<<"database">>, Qs)),
        ?assertEqual(<<"JSON">>, maps:get(<<"default_format">>, Qs)),
        ?assertEqual(<<"us-east">>, maps:get(<<"param_region">>, Qs)),
        ?assertEqual(<<"200">>, maps:get(<<"param_min_status">>, Qs)),
        ?assertEqual(<<"30">>, maps:get(<<"max_execution_time">>, Qs)),
        Hdrs = maps:get(headers, Captured),
        ?assertEqual(<<"analyst">>, maps:get(<<"x-clickhouse-user">>, Hdrs)),
        ?assertEqual(<<"s3cr3t-ch-key">>, maps:get(<<"x-clickhouse-key">>, Hdrs)),

        %% Positional list params (param_1, param_2) + sql key alias + database override
        {200, Resp2} = http_json(post, HttpPort, "/rpc/v1/native/analytics_sql/query", #{
            <<"sql">> => <<"SELECT * FROM events WHERE region = {1:String} AND code = {2:UInt16}">>,
            <<"params">> => [<<"eu-west">>, 500],
            <<"database">> => <<"override_db">>
        }),
        ?assertEqual(true, maps:get(<<"ok">>, Resp2)),
        Captured2 = receive {ch_req, R2} -> R2 after 2000 -> error(no_clickhouse_request_2) end,
        Qs2 = maps:get(query, Captured2),
        ?assertEqual(<<"override_db">>, maps:get(<<"database">>, Qs2)),
        ?assertEqual(<<"eu-west">>, maps:get(<<"param_1">>, Qs2)),
        ?assertEqual(<<"500">>, maps:get(<<"param_2">>, Qs2))
    after
        MockPid ! stop,
        clear_env()
    end.

%%%===================================================================
%%% 5. Basic Auth, Exec, Datasets & ClickHouse Error Propagation
%%%===================================================================

test_clickhouse_exec_datasets_auth_and_errors(#{http_port := HttpPort}) ->
    clear_env(),
    Self = self(),
    Handler = fun(#{body := Body} = Req) ->
        Self ! {ch_req, Req},
        case binary:match(Body, <<"BAD SQL">>) of
            nomatch ->
                case binary:match(Body, <<"system.tables">>) of
                    nomatch ->
                        %% Exec DDL response: empty body + X-ClickHouse-Summary header
                        {200, [
                            {"X-ClickHouse-Query-Id", "qid-exec-99"},
                            {"X-ClickHouse-Summary", "{\"written_rows\":\"0\",\"elapsed_ns\":\"120000\"}"}
                        ], <<>>};
                    _ ->
                        DatasetsJson = workerd_rpc_config:json_encode(#{
                            <<"meta">> => [#{<<"name">> => <<"name">>, <<"type">> => <<"String">>}],
                            <<"data">> => [
                                #{<<"name">> => <<"http_logs">>, <<"engine">> => <<"MergeTree">>, <<"total_rows">> => 1000, <<"total_bytes">> => 65536},
                                #{<<"name">> => <<"worker_traces">>, <<"engine">> => <<"MergeTree">>, <<"total_rows">> => 250, <<"total_bytes">> => 16384}
                            ],
                            <<"rows">> => 2,
                            <<"statistics">> => #{<<"elapsed">> => 0.001}
                        }),
                        {200, [{"X-ClickHouse-Query-Id", "qid-ds-01"}], DatasetsJson}
                end;
            _ ->
                {400, [{"X-ClickHouse-Exception-Code", "62"}],
                 <<"Code: 62. DB::Exception: Syntax error near BAD SQL">>}
        end
    end,
    {MockPid, MockPort} = start_mock_clickhouse(Handler),
    try
        MockUrl = lists:flatten(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        true = os:putenv("BINDING_ANALYTICS_SQL_CLICKHOUSE_URL", MockUrl),
        true = os:putenv("BINDING_ANALYTICS_SQL_DATABASE", "telemetry"),
        true = os:putenv("BINDING_ANALYTICS_SQL_USER", "ch_admin"),
        true = os:putenv("BINDING_ANALYTICS_SQL_PASSWORD", "topsecret"),
        true = os:putenv("BINDING_ANALYTICS_SQL_AUTH_MODE", "basic"),

        %% 1. Exec DDL with Basic Auth
        {200, ExecResp} = http_json(post, HttpPort, "/rpc/v1/native/analytics_sql/exec", #{
            <<"sql">> => <<"CREATE TABLE IF NOT EXISTS http_logs (ts DateTime, status UInt16) ENGINE = MergeTree ORDER BY ts">>
        }),
        ?assertEqual(true, maps:get(<<"ok">>, ExecResp)),
        ExecRes = maps:get(<<"result">>, ExecResp),
        ?assertEqual(true, maps:get(<<"ok">>, ExecRes)),
        ?assertEqual(<<"telemetry">>, maps:get(<<"database">>, ExecRes)),
        ?assertEqual(<<"qid-exec-99">>, maps:get(<<"query_id">>, ExecRes)),
        ?assertEqual(<<"0">>, maps:get(<<"written_rows">>, maps:get(<<"summary">>, ExecRes))),

        CapExec = receive {ch_req, R1} -> R1 after 2000 -> error(no_exec_req) end,
        ExpectedBasic = <<"Basic ", (base64:encode(<<"ch_admin:topsecret">>))/binary>>,
        ?assertEqual(ExpectedBasic, maps:get(<<"authorization">>, maps:get(headers, CapExec))),

        %% 2. Datasets listing
        {200, DsResp} = http_json(post, HttpPort, "/rpc/v1/native/analytics_sql/datasets", #{}),
        ?assertEqual(true, maps:get(<<"ok">>, DsResp)),
        DsRes = maps:get(<<"result">>, DsResp),
        ?assertEqual(<<"telemetry">>, maps:get(<<"database">>, DsRes)),
        ?assertEqual(2, maps:get(<<"rows">>, DsRes)),
        ?assertEqual(2, length(maps:get(<<"datasets">>, DsRes))),
        CapDs = receive {ch_req, R2} -> R2 after 2000 -> error(no_ds_req) end,
        ?assertEqual(<<"telemetry">>, maps:get(<<"param_db">>, maps:get(query, CapDs))),

        %% 3. ClickHouse SQL syntax error propagation
        {400, ErrResp} = http_json(post, HttpPort, "/rpc/v1/native/analytics_sql/query", #{
            <<"query">> => <<"BAD SQL SYNTAX">>
        }),
        ?assertEqual(false, maps:get(<<"ok">>, ErrResp)),
        ErrObj = maps:get(<<"error">>, ErrResp),
        ?assertEqual(<<"clickhouse_error">>, maps:get(<<"code">>, ErrObj)),
        ?assertNotEqual(nomatch, binary:match(maps:get(<<"message">>, ErrObj), <<"code 62">>)),
        _ = receive {ch_req, _} -> ok after 2000 -> error(no_err_req) end,

        %% Stats counters incremented
        Stats = workerd_binding_analytics_sql:stats(),
        ?assert(maps:get(<<"queries_executed">>, Stats) >= 1),
        ?assert(maps:get(<<"execs_executed">>, Stats) >= 1),
        ?assert(maps:get(<<"errors">>, Stats) >= 1)
    after
        MockPid ! stop,
        clear_env()
    end.

%%%===================================================================
%%% 6. BINDINGS_CONFIG_JSON Fallback & Validation Errors
%%%===================================================================

test_bindings_config_json_and_validation(#{http_port := HttpPort}) ->
    clear_env(),
    Handler = fun(_Req) ->
        RespJson = workerd_rpc_config:json_encode(#{
            <<"meta">> => [#{<<"name">> => <<"one">>, <<"type">> => <<"UInt8">>}],
            <<"data">> => [#{<<"one">> => 1}],
            <<"rows">> => 1
        }),
        {200, [], RespJson}
    end,
    {MockPid, MockPort} = start_mock_clickhouse(Handler),
    try
        CfgJson = workerd_rpc_config:json_encode(#{
            <<"analytics_sql">> => #{
                <<"enabled">> => true,
                <<"clickhouseUrl">> => iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [MockPort])),
                <<"database">> => <<"json_cfg_db">>,
                <<"username">> => <<"json_user">>
            }
        }),
        true = os:putenv("BINDINGS_CONFIG_JSON", binary_to_list(CfgJson)),

        {200, Resp} = http_json(post, HttpPort, "/rpc/v1/native/analytics_sql/query", #{
            <<"query">> => <<"SELECT 1 AS one">>
        }),
        ?assertEqual(true, maps:get(<<"ok">>, Resp)),
        ?assertEqual([#{<<"one">> => 1}], maps:get(<<"data">>, maps:get(<<"result">>, Resp))),

        %% Empty SQL returns invalid_query
        {400, EmptyResp} = http_json(post, HttpPort, "/rpc/v1/native/analytics_sql/query", #{<<"query">> => <<"   ">>}),
        ?assertEqual(<<"invalid_query">>, maps:get(<<"code">>, maps:get(<<"error">>, EmptyResp))),

        %% Unsupported op returns unsupported_op
        {400, UnkResp} = http_json(post, HttpPort, "/rpc/v1/native/analytics_sql/bogus_op", #{}),
        ?assertEqual(<<"unsupported_op">>, maps:get(<<"code">>, maps:get(<<"error">>, UnkResp)))
    after
        MockPid ! stop,
        clear_env()
    end.

%%%===================================================================
%%% Local Mock ClickHouse HTTP Server & Helpers
%%%===================================================================

clear_env() ->
    Vars = [
        "BINDINGS_CONFIG_JSON",
        "BINDING_ANALYTICS_SQL_ENABLED",
        "BINDING_ANALYTICS_SQL_CLICKHOUSE_URL",
        "BINDING_ANALYTICS_SQL_DATABASE",
        "BINDING_ANALYTICS_SQL_USER",
        "BINDING_ANALYTICS_SQL_PASSWORD",
        "BINDING_ANALYTICS_SQL_PROVIDER",
        "BINDING_ANALYTICS_SQL_AUTH_MODE",
        "BINDING_ANALYTICS_SQL_TIMEOUT_MS",
        "BINDING_ANALYTICS_SQL_TLS_INSECURE"
    ],
    lists:foreach(fun os:unsetenv/1, Vars),
    ok.

http_json(Method, Port, Path, BodyMap) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    Body = workerd_rpc_config:json_encode(BodyMap),
    {ok, {{_, Status, _}, _, RespBody}} =
        httpc:request(Method, {Url, [], "application/json", Body}, [{timeout, 5000}], [{body_format, binary}]),
    {ok, Decoded} = workerd_rpc_config:json_decode(RespBody),
    {Status, Decoded}.

start_mock_clickhouse(Handler) ->
    {ok, ListenSock} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(ListenSock),
    Pid = spawn_link(fun() -> mock_accept_loop(ListenSock, Handler) end),
    {Pid, Port}.

mock_accept_loop(ListenSock, Handler) ->
    receive
        stop ->
            gen_tcp:close(ListenSock),
            ok
    after 0 ->
        case gen_tcp:accept(ListenSock, 100) of
            {ok, Sock} ->
                spawn(fun() -> handle_mock_conn(Sock, Handler) end),
                mock_accept_loop(ListenSock, Handler);
            {error, timeout} ->
                mock_accept_loop(ListenSock, Handler);
            {error, _} ->
                ok
        end
    end.

handle_mock_conn(Sock, Handler) ->
    try
        case read_http_request(Sock, <<>>) of
            {ok, Method, RawTarget, Headers, Body} ->
                {Path, QueryMap} = parse_target(RawTarget),
                Req = #{
                    method => Method,
                    path => Path,
                    query => QueryMap,
                    headers => Headers,
                    body => Body
                },
                {Status, RespHdrs, RespBody} = Handler(Req),
                Reason = case Status of 200 -> "OK"; 400 -> "Bad Request"; _ -> "Error" end,
                HdrLines = [
                    [K, ": ", V, "\r\n"] || {K, V} <- RespHdrs
                ],
                Resp = iolist_to_binary([
                    io_lib:format("HTTP/1.1 ~p ~s\r\n", [Status, Reason]),
                    "Content-Length: ", integer_to_list(byte_size(RespBody)), "\r\n",
                    "Connection: close\r\n",
                    HdrLines,
                    "\r\n",
                    RespBody
                ]),
                _ = gen_tcp:send(Sock, Resp);
            error ->
                ok
        end
    after
        gen_tcp:close(Sock)
    end.

read_http_request(Sock, Acc) ->
    case binary:match(Acc, <<"\r\n\r\n">>) of
        {Pos, 4} ->
            <<Head:Pos/binary, "\r\n\r\n", Rest/binary>> = Acc,
            [ReqLine | HdrLines] = binary:split(Head, <<"\r\n">>, [global]),
            [Method, Target | _] = binary:split(ReqLine, <<" ">>, [global]),
            Headers = parse_headers(HdrLines),
            ContentLen = workerd_rpc_config:to_integer(maps:get(<<"content-length">>, Headers, <<"0">>), 0),
            Body = read_exact(Sock, Rest, ContentLen),
            {ok, Method, Target, Headers, Body};
        nomatch ->
            case gen_tcp:recv(Sock, 0, 2000) of
                {ok, Chunk} -> read_http_request(Sock, <<Acc/binary, Chunk/binary>>);
                _ -> error
            end
    end.

read_exact(_Sock, Buf, Len) when byte_size(Buf) >= Len ->
    binary:part(Buf, 0, Len);
read_exact(Sock, Buf, Len) ->
    case gen_tcp:recv(Sock, 0, 2000) of
        {ok, Chunk} -> read_exact(Sock, <<Buf/binary, Chunk/binary>>, Len);
        _ -> Buf
    end.

parse_headers(Lines) ->
    lists:foldl(
        fun(Line, Acc) ->
            case binary:split(Line, <<":">>) of
                [K, V] ->
                    Acc#{string:lowercase(string:trim(K)) => string:trim(V)};
                _ ->
                    Acc
            end
        end,
        #{},
        Lines
    ).

parse_target(RawTarget) ->
    case binary:split(RawTarget, <<"?">>) of
        [Path, QueryBin] ->
            Pairs = case uri_string:dissect_query(binary_to_list(QueryBin)) of
                {error, _, _} -> [];
                P -> P
            end,
            QMap = lists:foldl(
                fun({K, V}, Acc) ->
                    ValBin = case V of
                        true -> <<>>;
                        _ -> unicode:characters_to_binary(V)
                    end,
                    Acc#{unicode:characters_to_binary(K) => ValBin}
                end,
                #{},
                Pairs
            ),
            {Path, QMap};
        [Path] ->
            {Path, #{}}
    end.
