-module(workerd_binding_analytics_sql).
-behaviour(workerd_native_binding).

%% Cloudflare Workers Analytics SQL Binding ([analytics], types: analytics_sql, analytics).
%% Real ClickHouse HTTP API downstream connector:
%%   POST /?database=<db>&default_format=JSON&param_<k>=<v>
%%   Headers: X-ClickHouse-User / X-ClickHouse-Key (or Authorization: Basic when auth_mode=basic)
%% Returns {error, <<"downstream_not_configured">>, ...} (HTTP 412) when ClickHouse URL is unset.

-export([
    info/0,
    init/1,
    handle_rpc/3,
    stats/0
]).

-define(STATS_TAB, workerd_binding_analytics_sql_stats).
-define(DEFAULT_TIMEOUT_MS, 15000).
-define(DOWNSTREAM_HINT,
    <<"Analytics SQL requires a ClickHouse downstream service. "
      "Configure Helm bindings.analytics_sql.enabled=true and bindings.analytics_sql.clickhouseUrl "
      "(or set env BINDING_ANALYTICS_SQL_CLICKHOUSE_URL, BINDING_ANALYTICS_SQL_DATABASE, "
      "BINDING_ANALYTICS_SQL_USER, BINDING_ANALYTICS_SQL_PASSWORD).">>).

%%%===================================================================
%%% workerd_native_binding callbacks
%%%===================================================================

info() ->
    Cfg = resolve_config(#{}),
    #{
        key => <<"analytics_sql">>,
        name => <<"Analytics SQL binding">>,
        wrangler_types => [<<"analytics_sql">>, <<"analytics">>],
        category => <<"Observability">>,
        description => <<"Parameterized SQL queries over Analytics Engine datasets and platform telemetry via ClickHouse HTTP API">>,
        toml_block => <<"[analytics]">>,
        docs_url => <<"https://developers.cloudflare.com/workers/runtime-apis/bindings/analytics-sql/">>,
        default_enabled => true,
        backend => <<"clickhouse">>,
        methods => [<<"query">>, <<"exec">>, <<"datasets">>],
        requires_downstream => true,
        downstream_configured => maps:get(configured, Cfg),
        downstream_provider => maps:get(provider, Cfg),
        downstream_hint => ?DOWNSTREAM_HINT
    }.

init(_Config) ->
    ensure_stats_table(),
    ok.

stats() ->
    Cfg = resolve_config(#{}),
    Configured = maps:get(configured, Cfg),
    Queries = read_stat(queries_executed, 0),
    Execs = read_stat(execs_executed, 0),
    Errors = read_stat(errors, 0),
    #{
        <<"requires_downstream">> => true,
        <<"downstream_configured">> => Configured,
        <<"downstream_provider">> => maps:get(provider, Cfg),
        <<"downstream_hint">> => ?DOWNSTREAM_HINT,
        <<"database">> => maps:get(database, Cfg),
        <<"queries_executed">> => Queries,
        <<"execs_executed">> => Execs,
        <<"errors">> => Errors,
        <<"resource_count">> => case Configured of true -> 1; false -> 0 end
    }.

handle_rpc(<<"query">>, Payload, Meta) ->
    with_configured_clickhouse(Meta, fun(Cfg) ->
        do_query(Payload, Cfg)
    end);
handle_rpc(<<"exec">>, Payload, Meta) ->
    with_configured_clickhouse(Meta, fun(Cfg) ->
        do_exec(Payload, Cfg)
    end);
handle_rpc(<<"datasets">>, Payload, Meta) ->
    with_configured_clickhouse(Meta, fun(Cfg) ->
        do_datasets(Payload, Cfg)
    end);
handle_rpc(Op, _Payload, _Meta) ->
    {error, <<"unsupported_op">>,
     <<"Unsupported analytics_sql operation: ", (workerd_rpc_config:to_binary(Op))/binary>>}.

%%%===================================================================
%%% Core Operations
%%%===================================================================

do_query(Payload, Cfg) ->
    Sql = extract_sql(Payload),
    case Sql of
        <<>> ->
            {error, <<"invalid_query">>, <<"SQL query string is required (provide 'query' or 'sql')">>};
        _ ->
            Db = resolve_database(Payload, Cfg),
            Format = resolve_format(Payload, <<"JSON">>),
            Params = maps:get(<<"params">>, Payload, #{}),
            Settings = workerd_rpc_config:ensure_map(maps:get(<<"settings">>, Payload, #{})),
            case execute_clickhouse(Cfg, Db, Format, Sql, Params, Settings) of
                {ok, RespHdrs, RespBody} ->
                    inc_stat(queries_executed),
                    {ok, format_query_response(Format, RespHdrs, RespBody)};
                {error, Code, Msg} ->
                    inc_stat(errors),
                    {error, Code, Msg}
            end
    end.

do_exec(Payload, Cfg) ->
    Sql = extract_sql(Payload),
    case Sql of
        <<>> ->
            {error, <<"invalid_query">>, <<"SQL statement is required (provide 'sql' or 'query')">>};
        _ ->
            Db = resolve_database(Payload, Cfg),
            Format = resolve_format(Payload, <<"JSON">>),
            Params = maps:get(<<"params">>, Payload, #{}),
            Settings = workerd_rpc_config:ensure_map(maps:get(<<"settings">>, Payload, #{})),
            case execute_clickhouse(Cfg, Db, Format, Sql, Params, Settings) of
                {ok, RespHdrs, RespBody} ->
                    inc_stat(execs_executed),
                    Base = format_query_response(Format, RespHdrs, RespBody),
                    Summary = parse_summary_header(RespHdrs),
                    {ok, Base#{
                        <<"ok">> => true,
                        <<"database">> => Db,
                        <<"summary">> => Summary
                    }};
                {error, Code, Msg} ->
                    inc_stat(errors),
                    {error, Code, Msg}
            end
    end.

do_datasets(Payload, Cfg) ->
    Db = resolve_database(Payload, Cfg),
    Sql = <<"SELECT name, engine, total_rows, total_bytes "
            "FROM system.tables "
            "WHERE database = {db:String} "
            "ORDER BY name">>,
    Params = #{<<"db">> => Db},
    case execute_clickhouse(Cfg, Db, <<"JSON">>, Sql, Params, #{}) of
        {ok, RespHdrs, RespBody} ->
            inc_stat(queries_executed),
            Parsed = format_query_response(<<"JSON">>, RespHdrs, RespBody),
            {ok, #{
                <<"database">> => Db,
                <<"datasets">> => maps:get(<<"data">>, Parsed, []),
                <<"meta">> => maps:get(<<"meta">>, Parsed, []),
                <<"rows">> => maps:get(<<"rows">>, Parsed, 0),
                <<"statistics">> => maps:get(<<"statistics">>, Parsed, #{}),
                <<"query_id">> => maps:get(<<"query_id">>, Parsed, <<>>)
            }};
        {error, Code, Msg} ->
            inc_stat(errors),
            {error, Code, Msg}
    end.

%%%===================================================================
%%% ClickHouse HTTP Client
%%%===================================================================

execute_clickhouse(Cfg, Database, Format, Sql, Params, Settings) ->
    BaseUrl = maps:get(url, Cfg),
    TimeoutMs = maps:get(timeout_ms, Cfg),
    Url = build_clickhouse_url(BaseUrl, Database, Format, Params, Settings),
    Headers = build_clickhouse_headers(Cfg),
    ensure_http_clients(BaseUrl),
    HttpOpts = build_http_opts(BaseUrl, TimeoutMs, Cfg),
    Req = {Url, Headers, "text/plain; charset=utf-8", Sql},
    case httpc:request(post, Req, HttpOpts, [{body_format, binary}]) of
        {ok, {{_Vsn, Status, _Reason}, RespHdrs, RespBody}} when Status >= 200, Status < 300 ->
            {ok, RespHdrs, RespBody};
        {ok, {{_Vsn, Status, _Reason}, RespHdrs, RespBody}} ->
            ExcCode = header_value(RespHdrs, "x-clickhouse-exception-code", <<>>),
            BodyTrim = string:trim(RespBody),
            Msg = case ExcCode of
                <<>> ->
                    iolist_to_binary(io_lib:format("ClickHouse HTTP ~p: ~s", [Status, BodyTrim]));
                _ ->
                    iolist_to_binary(io_lib:format("ClickHouse HTTP ~p (code ~s): ~s", [Status, ExcCode, BodyTrim]))
            end,
            {error, <<"clickhouse_error">>, Msg};
        {error, Reason} ->
            Msg = iolist_to_binary(io_lib:format("ClickHouse HTTP request failed: ~p", [Reason])),
            {error, <<"clickhouse_connection_error">>, Msg}
    end.

build_clickhouse_url(BaseUrlBin, Database, Format, Params, Settings) ->
    BaseStr = binary_to_list(BaseUrlBin),
    Parsed = uri_string:parse(BaseStr),
    ExistingQuery = case maps:get(query, Parsed, "") of
        "" -> [];
        QStr ->
            case uri_string:dissect_query(QStr) of
                {error, _, _} -> [];
                Pairs -> Pairs
            end
    end,
    BasePairs = [
        {"database", binary_to_list(Database)},
        {"default_format", binary_to_list(Format)}
    ],
    ParamPairs = encode_query_params(Params),
    SettingPairs = encode_settings(Settings),
    AllPairs = ExistingQuery ++ BasePairs ++ SettingPairs ++ ParamPairs,
    QueryStr = uri_string:compose_query(AllPairs),
    Path = case maps:get(path, Parsed, "") of
        "" -> "/";
        P -> P
    end,
    Rebuilt = Parsed#{path => Path, query => QueryStr},
    uri_string:recompose(Rebuilt).

encode_query_params(Params) when is_map(Params) ->
    Sorted = lists:sort(maps:to_list(Params)),
    lists:filtermap(
        fun({K, V}) ->
            KeyStr = binary_to_list(string:trim(workerd_rpc_config:to_binary(K))),
            case KeyStr of
                "" -> false;
                _ -> {true, {"param_" ++ KeyStr, param_value_to_string(V)}}
            end
        end,
        Sorted
    );
encode_query_params(Params) when is_list(Params) ->
    Indexed = lists:zip(lists:seq(1, length(Params)), Params),
    [{"param_" ++ integer_to_list(Idx), param_value_to_string(V)} || {Idx, V} <- Indexed];
encode_query_params(_) ->
    [].

encode_settings(Settings) when is_map(Settings) ->
    Reserved = [<<"database">>, <<"default_format">>, <<"query">>],
    Sorted = lists:sort(maps:to_list(Settings)),
    lists:filtermap(
        fun({K, V}) ->
            KeyBin = string:trim(workerd_rpc_config:to_binary(K)),
            LowKey = string:lowercase(KeyBin),
            case KeyBin =:= <<>> orelse lists:member(LowKey, Reserved) of
                true -> false;
                false -> {true, {binary_to_list(KeyBin), param_value_to_string(V)}}
            end
        end,
        Sorted
    );
encode_settings(_) ->
    [].

param_value_to_string(null) -> "\\N";
param_value_to_string(undefined) -> "\\N";
param_value_to_string(true) -> "1";
param_value_to_string(false) -> "0";
param_value_to_string(V) when is_integer(V) -> integer_to_list(V);
param_value_to_string(V) when is_float(V) -> binary_to_list(float_to_binary(V, [short]));
param_value_to_string(V) when is_binary(V) -> binary_to_list(V);
param_value_to_string(V) when is_map(V); is_list(V) ->
    binary_to_list(workerd_rpc_config:json_encode(V));
param_value_to_string(V) ->
    binary_to_list(workerd_rpc_config:to_binary(V)).

build_clickhouse_headers(Cfg) ->
    User = maps:get(user, Cfg, <<>>),
    Password = maps:get(password, Cfg, <<>>),
    AuthMode = maps:get(auth_mode, Cfg, <<"headers">>),
    Base = [{"Accept", "application/json"}],
    case {AuthMode, User, Password} of
        {_, <<>>, <<>>} ->
            Base;
        {<<"basic">>, U, P} ->
            Creds = base64:encode(<<U/binary, ":", P/binary>>),
            [{"Authorization", "Basic " ++ binary_to_list(Creds)} | Base];
        {_, U, <<>>} ->
            [{"X-ClickHouse-User", binary_to_list(U)} | Base];
        {_, <<>>, P} ->
            [{"X-ClickHouse-User", "default"}, {"X-ClickHouse-Key", binary_to_list(P)} | Base];
        {_, U, P} ->
            [{"X-ClickHouse-User", binary_to_list(U)}, {"X-ClickHouse-Key", binary_to_list(P)} | Base]
    end.

ensure_http_clients(UrlBin) ->
    _ = application:ensure_all_started(inets),
    case is_https(UrlBin) of
        true ->
            _ = application:ensure_all_started(ssl),
            ok;
        false ->
            ok
    end.

build_http_opts(UrlBin, TimeoutMs, Cfg) ->
    Base = [{timeout, TimeoutMs}, {connect_timeout, min(TimeoutMs, 5000)}],
    case is_https(UrlBin) of
        false ->
            Base;
        true ->
            SslOpts = case maps:get(tls_insecure, Cfg, false) of
                true ->
                    [{verify, verify_none}];
                false ->
                    try public_key:cacerts_get() of
                        CaCerts when is_list(CaCerts), CaCerts =/= [] ->
                            [{verify, verify_peer}, {cacerts, CaCerts}];
                        _ ->
                            [{verify, verify_none}]
                    catch
                        _:_ ->
                            [{verify, verify_none}]
                    end
            end,
            [{ssl, SslOpts} | Base]
    end.

is_https(UrlBin) ->
    Low = string:lowercase(UrlBin),
    binary:match(Low, <<"https://">>) =:= {0, 8}.

%%%===================================================================
%%% Response Normalization
%%%===================================================================

format_query_response(Format, RespHdrs, RespBody) ->
    QueryId = header_value(RespHdrs, "x-clickhouse-query-id", <<>>),
    Trimmed = string:trim(RespBody),
    case Trimmed of
        <<>> ->
            #{
                <<"data">> => [],
                <<"meta">> => [],
                <<"rows">> => 0,
                <<"rows_before_limit_at_least">> => 0,
                <<"statistics">> => #{},
                <<"query_id">> => QueryId
            };
        _ ->
            case workerd_rpc_config:json_decode(Trimmed) of
                {ok, Decoded} when is_map(Decoded) ->
                    Data = case maps:get(<<"data">>, Decoded, []) of
                        L when is_list(L) -> L;
                        _ -> []
                    end,
                    MetaCols = case maps:get(<<"meta">>, Decoded, []) of
                        M when is_list(M) -> M;
                        _ -> []
                    end,
                    Rows = workerd_rpc_config:to_integer(
                        maps:get(<<"rows">>, Decoded, length(Data)),
                        length(Data)
                    ),
                    RowsBefore = workerd_rpc_config:to_integer(
                        maps:get(<<"rows_before_limit_at_least">>, Decoded, Rows),
                        Rows
                    ),
                    Statistics = workerd_rpc_config:ensure_map(
                        maps:get(<<"statistics">>, Decoded, #{})
                    ),
                    #{
                        <<"data">> => Data,
                        <<"meta">> => MetaCols,
                        <<"rows">> => Rows,
                        <<"rows_before_limit_at_least">> => RowsBefore,
                        <<"statistics">> => Statistics,
                        <<"query_id">> => QueryId
                    };
                _ ->
                    #{
                        <<"raw">> => RespBody,
                        <<"format">> => Format,
                        <<"data">> => [],
                        <<"meta">> => [],
                        <<"rows">> => 0,
                        <<"rows_before_limit_at_least">> => 0,
                        <<"statistics">> => #{},
                        <<"query_id">> => QueryId
                    }
            end
    end.

parse_summary_header(RespHdrs) ->
    case header_value(RespHdrs, "x-clickhouse-summary", <<>>) of
        <<>> ->
            #{};
        Raw ->
            case workerd_rpc_config:json_decode(Raw) of
                {ok, Map} when is_map(Map) -> Map;
                _ -> #{}
            end
    end.

header_value([], _LowerName, Default) ->
    Default;
header_value([{K, V} | Rest], LowerName, Default) ->
    case string:lowercase(K) =:= LowerName of
        true -> workerd_rpc_config:to_binary(V);
        false -> header_value(Rest, LowerName, Default)
    end.

%%%===================================================================
%%% Configuration & Downstream Guard
%%%===================================================================

with_configured_clickhouse(Meta, Fun) ->
    Cfg = resolve_config(Meta),
    case maps:get(configured, Cfg) of
        false ->
            {error, <<"downstream_not_configured">>, ?DOWNSTREAM_HINT};
        true ->
            Fun(Cfg)
    end.

resolve_config(Meta) ->
    BindingCfg = workerd_rpc_config:binding_config(<<"analytics_sql">>),
    MetaCfg = workerd_rpc_config:ensure_map(maps:get(<<"config">>, workerd_rpc_config:ensure_map(Meta), #{})),
    MergedCfg = maps:merge(MetaCfg, BindingCfg),
    Url = string:trim(pick_cfg(
        ["BINDING_ANALYTICS_SQL_CLICKHOUSE_URL"],
        MergedCfg,
        [<<"clickhouseUrl">>, <<"clickhouse_url">>, <<"endpoint">>, <<"url">>],
        <<>>
    )),
    Database = case string:trim(pick_cfg(
        ["BINDING_ANALYTICS_SQL_DATABASE"],
        MergedCfg,
        [<<"database">>, <<"db">>],
        <<"default">>
    )) of
        <<>> -> <<"default">>;
        Db -> Db
    end,
    User = string:trim(pick_cfg(
        ["BINDING_ANALYTICS_SQL_USER"],
        MergedCfg,
        [<<"username">>, <<"user">>],
        <<>>
    )),
    Password = pick_cfg(
        ["BINDING_ANALYTICS_SQL_PASSWORD"],
        MergedCfg,
        [<<"password">>, <<"key">>],
        <<>>
    ),
    Provider = case string:trim(pick_cfg(
        ["BINDING_ANALYTICS_SQL_PROVIDER"],
        MergedCfg,
        [<<"provider">>],
        <<"clickhouse">>
    )) of
        <<>> -> <<"clickhouse">>;
        P -> P
    end,
    AuthMode = string:lowercase(string:trim(pick_cfg(
        ["BINDING_ANALYTICS_SQL_AUTH_MODE"],
        MergedCfg,
        [<<"authMode">>, <<"auth_mode">>],
        <<"headers">>
    ))),
    TimeoutRaw = pick_cfg(
        ["BINDING_ANALYTICS_SQL_TIMEOUT_MS"],
        MergedCfg,
        [<<"timeout_ms">>, <<"timeoutMs">>],
        integer_to_binary(?DEFAULT_TIMEOUT_MS)
    ),
    TimeoutMs = max(200, workerd_rpc_config:to_integer(TimeoutRaw, ?DEFAULT_TIMEOUT_MS)),
    TlsInsecureRaw = string:lowercase(string:trim(pick_cfg(
        ["BINDING_ANALYTICS_SQL_TLS_INSECURE"],
        MergedCfg,
        [<<"tlsInsecure">>, <<"tls_insecure">>],
        <<"false">>
    ))),
    TlsInsecure = lists:member(TlsInsecureRaw, [<<"true">>, <<"1">>, <<"yes">>]),
    #{
        configured => Url =/= <<>>,
        url => Url,
        database => Database,
        user => User,
        password => Password,
        provider => Provider,
        auth_mode => AuthMode,
        timeout_ms => TimeoutMs,
        tls_insecure => TlsInsecure
    }.

pick_cfg(EnvKeys, CfgMap, MapKeys, Default) ->
    case first_env(EnvKeys) of
        undefined ->
            first_map_bin(CfgMap, MapKeys, Default);
        Val ->
            Val
    end.

first_env([]) ->
    undefined;
first_env([Key | Rest]) ->
    case os:getenv(Key) of
        false -> first_env(Rest);
        "" -> first_env(Rest);
        Val -> unicode:characters_to_binary(Val)
    end.

first_map_bin(_Map, [], Default) ->
    Default;
first_map_bin(Map, [Key | Rest], Default) ->
    case maps:find(Key, Map) of
        {ok, V} when V =/= undefined, V =/= null, V =/= <<>>, V =/= "" ->
            workerd_rpc_config:to_binary(V);
        _ ->
            first_map_bin(Map, Rest, Default)
    end.

extract_sql(Payload) ->
    Raw = case maps:get(<<"query">>, Payload, undefined) of
        Q when is_binary(Q), Q =/= <<>> -> Q;
        _ ->
            case maps:get(<<"sql">>, Payload, <<>>) of
                S when is_binary(S) -> S;
                Other -> workerd_rpc_config:to_binary(Other)
            end
    end,
    string:trim(Raw).

resolve_database(Payload, Cfg) ->
    case maps:get(<<"database">>, Payload, undefined) of
        Db when is_binary(Db) ->
            case string:trim(Db) of
                <<>> -> maps:get(database, Cfg, <<"default">>);
                Trimmed -> Trimmed
            end;
        _ ->
            maps:get(database, Cfg, <<"default">>)
    end.

resolve_format(Payload, Default) ->
    case maps:get(<<"format">>, Payload, undefined) of
        Fmt when is_binary(Fmt) ->
            case string:trim(Fmt) of
                <<>> -> Default;
                Trimmed -> Trimmed
            end;
        _ ->
            Default
    end.

%%%===================================================================
%%% ETS Stats Helpers
%%%===================================================================

ensure_stats_table() ->
    case ets:whereis(?STATS_TAB) of
        undefined ->
            try
                ets:new(?STATS_TAB, [named_table, public, set, {read_concurrency, true}, {write_concurrency, true}]),
                ok
            catch
                error:badarg -> ok
            end;
        _ ->
            ok
    end.

inc_stat(Key) ->
    ensure_stats_table(),
    _ = ets:update_counter(?STATS_TAB, Key, {2, 1}, {Key, 0}),
    ok.

read_stat(Key, Default) ->
    case ets:whereis(?STATS_TAB) of
        undefined ->
            Default;
        _ ->
            case ets:lookup(?STATS_TAB, Key) of
                [{_, Val}] -> Val;
                [] -> Default
            end
    end.
