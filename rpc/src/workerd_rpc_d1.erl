-module(workerd_rpc_d1).
-behaviour(gen_server).

-export([
    start_link/0,
    db_create/1,
    db_delete/1,
    db_list/0,
    query/3,
    batch/2,
    exec/2
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-define(DBS_TAB, workerd_rpc_d1_dbs).
-define(SCHEMAS_TAB, workerd_rpc_d1_schemas).
-define(ROWS_TAB, workerd_rpc_d1_rows).

%%%===================================================================
%%% Public API
%%%===================================================================

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

db_create(Db) ->
    gen_server:call(?MODULE, {db_create, workerd_rpc_config:to_binary(Db)}).

db_delete(Db) ->
    gen_server:call(?MODULE, {db_delete, workerd_rpc_config:to_binary(Db)}).

db_list() ->
    All = [Meta || {_Name, Meta} <- ets:tab2list(?DBS_TAB)],
    lists:sort(fun(A, B) -> maps:get(<<"name">>, A) =< maps:get(<<"name">>, B) end, All).

query(Db, Sql, Params) when is_list(Params) ->
    gen_server:call(?MODULE, {
        query,
        workerd_rpc_config:to_binary(Db),
        workerd_rpc_config:to_binary(Sql),
        Params
    }).

batch(Db, Statements) when is_list(Statements) ->
    gen_server:call(?MODULE, {batch, workerd_rpc_config:to_binary(Db), Statements}).

exec(Db, MultiSql) ->
    gen_server:call(?MODULE, {exec, workerd_rpc_config:to_binary(Db), workerd_rpc_config:to_binary(MultiSql)}).

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init([]) ->
    ets:new(?DBS_TAB, [named_table, set, protected, {read_concurrency, true}]),
    ets:new(?SCHEMAS_TAB, [named_table, set, protected, {read_concurrency, true}]),
    ets:new(?ROWS_TAB, [named_table, ordered_set, protected, {read_concurrency, true}]),
    {ok, #{}}.

handle_call({db_create, Db}, _From, State) ->
    ensure_db(Db),
    [{_, Meta}] = ets:lookup(?DBS_TAB, Db),
    {reply, {ok, Meta}, State};

handle_call({db_delete, Db}, _From, State) ->
    ets:delete(?DBS_TAB, Db),
    Schemas = ets:match_object(?SCHEMAS_TAB, {{Db, '_'}, '_'}),
    lists:foreach(fun({K, _}) -> ets:delete(?SCHEMAS_TAB, K) end, Schemas),
    Rows = ets:match_object(?ROWS_TAB, {{Db, '_', '_'}, '_'}),
    lists:foreach(fun({K, _}) -> ets:delete(?ROWS_TAB, K) end, Rows),
    {reply, ok, State};

handle_call({query, Db, Sql, Params}, _From, State) ->
    ensure_db(Db),
    {reply, exec_single(Db, Sql, Params), State};

handle_call({batch, Db, Statements}, _From, State) ->
    ensure_db(Db),
    Res = run_batch(Db, Statements, []),
    {reply, Res, State};

handle_call({exec, Db, MultiSql}, _From, State) ->
    ensure_db(Db),
    T0 = erlang:monotonic_time(millisecond),
    Stmts = split_sql_statements(MultiSql),
    case run_exec_list(Db, Stmts, 0) of
        {ok, Count} ->
            Dur = max(0, erlang:monotonic_time(millisecond) - T0),
            {reply, {ok, #{<<"count">> => Count, <<"duration">> => Dur}}, State};
        Err ->
            {reply, Err, State}
    end;

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

%%%===================================================================
%%% Pure-Erlang ETS SQL Engine
%%%===================================================================

ensure_db(Db) ->
    case ets:lookup(?DBS_TAB, Db) of
        [{_, _}] ->
            ok;
        [] ->
            ets:insert(?DBS_TAB, {Db, #{
                <<"uuid">> => Db,
                <<"name">> => Db,
                <<"version">> => <<"production">>,
                <<"created_at_ms">> => erlang:system_time(millisecond)
            }})
    end.

run_batch(_Db, [], Acc) ->
    {ok, lists:reverse(Acc)};
run_batch(Db, [Stmt | Rest], Acc) when is_map(Stmt) ->
    Sql = workerd_rpc_config:to_binary(maps:get(<<"sql">>, Stmt, <<>>)),
    Params = case maps:get(<<"params">>, Stmt, []) of
        L when is_list(L) -> L;
        _ -> []
    end,
    case exec_single(Db, Sql, Params) of
        {ok, R} -> run_batch(Db, Rest, [R | Acc]);
        Err -> Err
    end;
run_batch(Db, [Sql | Rest], Acc) ->
    case exec_single(Db, workerd_rpc_config:to_binary(Sql), []) of
        {ok, R} -> run_batch(Db, Rest, [R | Acc]);
        Err -> Err
    end.

run_exec_list(_Db, [], Count) ->
    {ok, Count};
run_exec_list(Db, [Sql | Rest], Count) ->
    case exec_single(Db, Sql, []) of
        {ok, _} -> run_exec_list(Db, Rest, Count + 1);
        Err -> Err
    end.

exec_single(Db, RawSql, Params) ->
    T0 = erlang:monotonic_time(millisecond),
    Sql = string:trim(strip_trailing_semicolon(string:trim(RawSql))),
    case Sql of
        <<>> ->
            {ok, ok_result([], 0, 0, 0, 0, 0)};
        _ ->
            case maybe_exec_sqlite3(Db, Sql, Params, T0) of
                fallback ->
                    Tokens = tokenize(Sql),
                    case parse_and_run(Db, Tokens, Params) of
                        {ok, {Rows, Changes, LastId, Read, Written}} ->
                            Dur = max(0, erlang:monotonic_time(millisecond) - T0),
                            {ok, ok_result(Rows, Changes, LastId, Read, Written, Dur)};
                        {error, Msg} ->
                            {error, <<"d1_sql_error">>, Msg}
                    end;
                SqliteResult ->
                    SqliteResult
            end
    end.

maybe_exec_sqlite3(Db, Sql, Params, T0) ->
    case workerd_rpc_config:d1_backend() of
        <<"sqlite">> ->
            case os:find_executable("sqlite3") of
                false ->
                    fallback;
                SqliteExe ->
                    DbFile = filename:join(binary_to_list(workerd_rpc_config:d1_data_dir()), binary_to_list(Db) ++ ".sqlite"),
                    _ = filelib:ensure_dir(DbFile),
                    BoundSql = bind_sqlite_params(Sql, Params),
                    Port = open_port(
                        {spawn_executable, SqliteExe},
                        [{args, ["-json", DbFile, binary_to_list(BoundSql)]}, binary, exit_status, stderr_to_stdout]
                    ),
                    case collect_port(Port, <<>>) of
                        {0, OutBin} ->
                            Dur = max(0, erlang:monotonic_time(millisecond) - T0),
                            Trimmed = string:trim(OutBin),
                            Rows = case Trimmed of
                                <<>> -> [];
                                _ ->
                                    case workerd_rpc_config:json_decode(Trimmed) of
                                        {ok, L} when is_list(L) -> L;
                                        _ -> []
                                    end
                            end,
                            {ok, ok_result(Rows, 0, 0, length(Rows), 0, Dur)};
                        {_, ErrBin} ->
                            {error, <<"d1_sql_error">>, string:trim(ErrBin)}
                    end
            end;
        _ ->
            fallback
    end.

bind_sqlite_params(Sql, []) ->
    Sql;
bind_sqlite_params(Sql, [P | Rest]) ->
    Lit = sqlite_literal(P),
    case binary:split(Sql, <<"?">>) of
        [Before, After] ->
            bind_sqlite_params(<<Before/binary, Lit/binary, After/binary>>, Rest);
        _ ->
            Sql
    end.

sqlite_literal(null) -> <<"NULL">>;
sqlite_literal(true) -> <<"1">>;
sqlite_literal(false) -> <<"0">>;
sqlite_literal(N) when is_integer(N) -> integer_to_binary(N);
sqlite_literal(F) when is_float(F) -> float_to_binary(F, [short]);
sqlite_literal(B) when is_binary(B) ->
    Esc = binary:replace(B, <<"'">>, <<"''">>, [global]),
    <<"'", Esc/binary, "'">>;
sqlite_literal(Other) ->
    sqlite_literal(workerd_rpc_config:to_binary(Other)).

collect_port(Port, Acc) ->
    receive
        {Port, {data, Chunk}} -> collect_port(Port, <<Acc/binary, Chunk/binary>>);
        {Port, {exit_status, Status}} -> {Status, Acc}
    after 10000 ->
        try port_close(Port) catch _:_ -> ok end,
        {1, <<"sqlite3 command timed out">>}
    end.

ok_result(Rows, Changes, LastId, Read, Written, Dur) ->
    #{
        <<"success">> => true,
        <<"results">> => Rows,
        <<"meta">> => #{
            <<"changes">> => Changes,
            <<"last_row_id">> => LastId,
            <<"rows_read">> => Read,
            <<"rows_written">> => Written,
            <<"duration">> => Dur
        }
    }.

%%%===================================================================
%%% Statement Dispatch
%%%===================================================================

parse_and_run(Db, [{word, U1}, {word, U2} | Rest], _Params) ->
    case {string:uppercase(U1), string:uppercase(U2)} of
        {<<"CREATE">>, <<"TABLE">>} ->
            run_create_table(Db, Rest);
        {<<"DROP">>, <<"TABLE">>} ->
            run_drop_table(Db, Rest);
        {<<"INSERT">>, _} ->
            run_insert(Db, [{word, U2} | Rest], _Params);
        {<<"SELECT">>, _} ->
            run_select(Db, [{word, U2} | Rest], _Params);
        {<<"UPDATE">>, _} ->
            run_update(Db, [{word, U2} | Rest], _Params);
        {<<"DELETE">>, <<"FROM">>} ->
            run_delete(Db, Rest, _Params);
        {<<"PRAGMA">>, _} ->
            {ok, {[], 0, 0, 0, 0}};
        _ ->
            {error, <<"Unsupported SQL statement">>}
    end;
parse_and_run(_Db, [{word, U1} | Rest], Params) ->
    case string:uppercase(U1) of
        <<"SELECT">> ->
            run_select_expr(Rest, Params);
        _ ->
            {error, <<"Unsupported SQL statement">>}
    end;
parse_and_run(_Db, _, _Params) ->
    {error, <<"Invalid or empty SQL statement">>}.

%% --- CREATE TABLE [IF NOT EXISTS] name (col1 TYPE, ...) ---

run_create_table(Db, Tokens0) ->
    {IfNotExists, Tokens1} = strip_if_not_exists(Tokens0),
    case Tokens1 of
        [{word, TblRaw}, lparen | ColTokens] ->
            Tbl = norm_ident(TblRaw),
            case parse_column_defs(ColTokens) of
                {ok, Cols, PkCol} ->
                    Key = {Db, Tbl},
                    case ets:lookup(?SCHEMAS_TAB, Key) of
                        [{_, _}] when not IfNotExists ->
                            {error, <<"Table already exists: ", Tbl/binary>>};
                        [{_, _}] ->
                            {ok, {[], 0, 0, 0, 0}};
                        [] ->
                            ets:insert(?SCHEMAS_TAB, {Key, #{
                                columns => Cols,
                                pk => PkCol,
                                next_rowid => 1
                            }}),
                            {ok, {[], 0, 0, 0, 0}}
                    end;
                {error, Msg} ->
                    {error, Msg}
            end;
        _ ->
            {error, <<"Malformed CREATE TABLE statement">>}
    end.

strip_if_not_exists([{word, A}, {word, B}, {word, C} | Rest]) ->
    case {string:uppercase(A), string:uppercase(B), string:uppercase(C)} of
        {<<"IF">>, <<"NOT">>, <<"EXISTS">>} -> {true, Rest};
        _ -> {false, [{word, A}, {word, B}, {word, C} | Rest]}
    end;
strip_if_not_exists(Tokens) ->
    {false, Tokens}.

parse_column_defs(Tokens) ->
    %% Strip trailing rparen
    Inner = take_until_matching_rparen(Tokens, 0, []),
    Groups = split_top_level_commas(Inner, 0, [], []),
    {Cols, PkCol} = lists:foldl(
        fun(Grp, {CAcc, PkAcc}) ->
            case Grp of
                [{word, First} | Rest] ->
                    UpFirst = string:uppercase(First),
                    case lists:member(UpFirst, [<<"PRIMARY">>, <<"UNIQUE">>, <<"CONSTRAINT">>, <<"FOREIGN">>, <<"CHECK">>]) of
                        true ->
                            {CAcc, PkAcc};
                        false ->
                            ColName = norm_ident(First),
                            Words = [string:uppercase(W) || {word, W} <- Rest],
                            IsPk = lists:member(<<"PRIMARY">>, Words),
                            {CAcc ++ [ColName], case IsPk of true -> ColName; false -> PkAcc end}
                    end;
                _ ->
                    {CAcc, PkAcc}
            end
        end,
        {[], undefined},
        Groups
    ),
    case Cols of
        [] -> {error, <<"CREATE TABLE requires at least one column">>};
        _ -> {ok, Cols, PkCol}
    end.

%% --- DROP TABLE [IF EXISTS] name ---

run_drop_table(Db, Tokens0) ->
    {IfExists, Tokens1} = case Tokens0 of
        [{word, A}, {word, B} | R] ->
            case {string:uppercase(A), string:uppercase(B)} of
                {<<"IF">>, <<"EXISTS">>} -> {true, R};
                _ -> {false, Tokens0}
            end;
        _ -> {false, Tokens0}
    end,
    case Tokens1 of
        [{word, TblRaw} | _] ->
            Tbl = norm_ident(TblRaw),
            case ets:lookup(?SCHEMAS_TAB, {Db, Tbl}) of
                [] when not IfExists ->
                    {error, <<"No such table: ", Tbl/binary>>};
                _ ->
                    ets:delete(?SCHEMAS_TAB, {Db, Tbl}),
                    Rows = ets:match_object(?ROWS_TAB, {{Db, Tbl, '_'}, '_'}),
                    lists:foreach(fun({K, _}) -> ets:delete(?ROWS_TAB, K) end, Rows),
                    {ok, {[], 0, 0, 0, 0}}
            end;
        _ ->
            {error, <<"Malformed DROP TABLE statement">>}
    end.

%% --- INSERT [OR REPLACE] INTO tbl [(cols)] VALUES (vals) ---

run_insert(Db, Tokens0, Params) ->
    {Replace, Tokens1} = case Tokens0 of
        [{word, A}, {word, B}, {word, C} | R] ->
            case {string:uppercase(A), string:uppercase(B), string:uppercase(C)} of
                {<<"OR">>, <<"REPLACE">>, <<"INTO">>} -> {true, R};
                _ -> {false, Tokens0}
            end;
        [{word, A} | R] ->
            case string:uppercase(A) of
                <<"INTO">> -> {false, R};
                _ -> {false, Tokens0}
            end;
        _ -> {false, Tokens0}
    end,
    case Tokens1 of
        [{word, TblRaw} | Rest1] ->
            Tbl = norm_ident(TblRaw),
            case ets:lookup(?SCHEMAS_TAB, {Db, Tbl}) of
                [] ->
                    {error, <<"No such table: ", Tbl/binary>>};
                [{_, #{columns := SchemaCols, pk := PkCol, next_rowid := NextId} = Schema}] ->
                    {TargetCols, Rest2} = case Rest1 of
                        [lparen | AfterLP] ->
                            {ColList, AfterRP} = extract_paren_group(AfterLP),
                            {[norm_ident(W) || {word, W} <- ColList], AfterRP};
                        _ ->
                            {SchemaCols, Rest1}
                    end,
                    case Rest2 of
                        [{word, ValKw}, lparen | AfterValsLP] ->
                            case string:uppercase(ValKw) of
                                <<"VALUES">> ->
                                    {ValTokens, _AfterValsRP} = extract_paren_group(AfterValsLP),
                                    ValExprs = split_top_level_commas(ValTokens, 0, [], []),
                                    {Values, _} = eval_expr_list(ValExprs, Params, 1, #{}),
                                    case length(Values) =:= length(TargetCols) of
                                        false ->
                                            {error, <<"Column count does not match value count">>};
                                        true ->
                                            BaseRow = maps:from_list([{C, null} || C <- SchemaCols]),
                                            Row0 = lists:foldl(
                                                fun({C, V}, Acc) -> Acc#{C => V} end,
                                                BaseRow,
                                                lists:zip(TargetCols, Values)
                                            ),
                                            {RowId, Row1} = assign_rowid(PkCol, NextId, Row0),
                                            case Replace of
                                                true when PkCol =/= undefined ->
                                                    delete_matching_pk(Db, Tbl, PkCol, maps:get(PkCol, Row1));
                                                _ ->
                                                    ok
                                            end,
                                            ets:insert(?ROWS_TAB, {{Db, Tbl, RowId}, Row1}),
                                            ets:insert(?SCHEMAS_TAB, {{Db, Tbl}, Schema#{next_rowid => max(NextId + 1, RowId + 1)}}),
                                            {ok, {[], 1, RowId, 0, 1}}
                                    end;
                                _ ->
                                    {error, <<"Expected VALUES in INSERT statement">>}
                            end;
                        _ ->
                            {error, <<"Malformed INSERT statement">>}
                    end
            end;
        _ ->
            {error, <<"Malformed INSERT statement">>}
    end.

assign_rowid(undefined, NextId, Row) ->
    {NextId, Row};
assign_rowid(PkCol, NextId, Row) ->
    case maps:get(PkCol, Row, null) of
        null ->
            {NextId, Row#{PkCol => NextId}};
        Int when is_integer(Int) ->
            {Int, Row};
        _ ->
            {NextId, Row}
    end.

delete_matching_pk(Db, Tbl, PkCol, PkVal) ->
    Rows = ets:match_object(?ROWS_TAB, {{Db, Tbl, '_'}, '_'}),
    lists:foreach(
        fun({Key, Row}) ->
            case maps:get(PkCol, Row, undefined) =:= PkVal of
                true -> ets:delete(?ROWS_TAB, Key);
                false -> ok
            end
        end,
        Rows
    ).

%% --- SELECT ... FROM tbl [WHERE ...] [ORDER BY ...] [LIMIT ...] ---

run_select_expr(Tokens, Params) ->
    %% Supports simple expressions like `SELECT 1` or `SELECT 1 AS n`
    {Val, _} = eval_value_token(hd(Tokens), Params, 1, #{}),
    {ok, {[#{<<"result">> => Val}], 0, 0, 0, 0}}.

run_select(Db, Tokens, Params) ->
    case split_keyword(Tokens, <<"FROM">>) of
        {SelectTokens, [{word, TblRaw} | Tail]} ->
            Tbl = norm_ident(TblRaw),
            case ets:lookup(?SCHEMAS_TAB, {Db, Tbl}) of
                [] ->
                    {error, <<"No such table: ", Tbl/binary>>};
                [{_, #{columns := SchemaCols}}] ->
                    {WhereTokens, OrderTokens, LimitVal, OffsetVal} = parse_clauses(Tail),
                    AllRows = [Row || {{_, _, _}, Row} <- ets:match_object(?ROWS_TAB, {{Db, Tbl, '_'}, '_'})],
                    RowsRead = length(AllRows),
                    Filtered = filter_rows(AllRows, WhereTokens, Params),
                    Ordered = order_rows(Filtered, OrderTokens),
                    Paged = apply_limit_offset(Ordered, LimitVal, OffsetVal),
                    Projected = project_rows(SelectTokens, SchemaCols, Paged),
                    {ok, {Projected, 0, 0, RowsRead, 0}}
            end;
        _ ->
            run_select_expr(Tokens, Params)
    end.

%% --- UPDATE tbl SET k = v, ... [WHERE ...] ---

run_update(Db, [{word, TblRaw}, {word, SetKw} | Rest], Params) ->
    case string:uppercase(SetKw) of
        <<"SET">> ->
            Tbl = norm_ident(TblRaw),
            case ets:lookup(?SCHEMAS_TAB, {Db, Tbl}) of
                [] ->
                    {error, <<"No such table: ", Tbl/binary>>};
                [{_, _Schema}] ->
                    {SetTokens, WhereTokens} = case split_keyword(Rest, <<"WHERE">>) of
                        {S, W} -> {S, W};
                        not_found -> {Rest, []}
                    end,
                    Assignments = split_top_level_commas(SetTokens, 0, [], []),
                    AllEntries = ets:match_object(?ROWS_TAB, {{Db, Tbl, '_'}, '_'}),
                    ParamStartForWhere = count_placeholders(SetTokens) + 1,
                    {Changed, Read} = lists:foldl(
                        fun({Key, Row}, {ChAcc, RdAcc}) ->
                            case matches_where(Row, WhereTokens, Params, ParamStartForWhere) of
                                true ->
                                    UpdatedRow = apply_assignments(Assignments, Row, Params, 1),
                                    ets:insert(?ROWS_TAB, {Key, UpdatedRow}),
                                    {ChAcc + 1, RdAcc + 1};
                                false ->
                                    {ChAcc, RdAcc + 1}
                            end
                        end,
                        {0, 0},
                        AllEntries
                    ),
                    {ok, {[], Changed, 0, Read, Changed}}
            end;
        _ ->
            {error, <<"Expected SET in UPDATE statement">>}
    end;
run_update(_Db, _, _Params) ->
    {error, <<"Malformed UPDATE statement">>}.

%% --- DELETE FROM tbl [WHERE ...] ---

run_delete(Db, [{word, TblRaw} | Rest], Params) ->
    Tbl = norm_ident(TblRaw),
    case ets:lookup(?SCHEMAS_TAB, {Db, Tbl}) of
        [] ->
            {error, <<"No such table: ", Tbl/binary>>};
        [{_, _Schema}] ->
            WhereTokens = case Rest of
                [{word, WKw} | WRest] ->
                    case string:uppercase(WKw) of
                        <<"WHERE">> -> WRest;
                        _ -> []
                    end;
                _ -> []
            end,
            AllEntries = ets:match_object(?ROWS_TAB, {{Db, Tbl, '_'}, '_'}),
            {Deleted, Read} = lists:foldl(
                fun({Key, Row}, {DelAcc, RdAcc}) ->
                    case matches_where(Row, WhereTokens, Params, 1) of
                        true ->
                            ets:delete(?ROWS_TAB, Key),
                            {DelAcc + 1, RdAcc + 1};
                        false ->
                            {DelAcc, RdAcc + 1}
                    end
                end,
                {0, 0},
                AllEntries
            ),
            {ok, {[], Deleted, 0, Read, Deleted}}
    end;
run_delete(_Db, _, _Params) ->
    {error, <<"Malformed DELETE statement">>}.

%%%===================================================================
%%% Clauses, Filtering, Sorting & Projection
%%%===================================================================

parse_clauses(Tokens) ->
    {BeforeLimit, LimitVal, OffsetVal} = extract_limit_offset(Tokens),
    {BeforeOrder, OrderTokens} = case split_keyword(BeforeLimit, <<"ORDER">>) of
        {BO, [{word, ByKw} | ORest]} ->
            case string:uppercase(ByKw) of
                <<"BY">> -> {BO, ORest};
                _ -> {BeforeLimit, []}
            end;
        _ ->
            {BeforeLimit, []}
    end,
    WhereTokens = case split_keyword(BeforeOrder, <<"WHERE">>) of
        {_, W} -> W;
        not_found -> []
    end,
    {WhereTokens, OrderTokens, LimitVal, OffsetVal}.

extract_limit_offset(Tokens) ->
    case split_keyword(Tokens, <<"LIMIT">>) of
        {Before, [{num, L} | AfterL]} ->
            Offset = case AfterL of
                [{word, OffKw}, {num, O} | _] ->
                    case string:uppercase(OffKw) of
                        <<"OFFSET">> -> O;
                        _ -> 0
                    end;
                _ -> 0
            end,
            {Before, L, Offset};
        _ ->
            {Tokens, undefined, 0}
    end.

filter_rows(Rows, [], _Params) ->
    Rows;
filter_rows(Rows, WhereTokens, Params) ->
    [R || R <- Rows, matches_where(R, WhereTokens, Params, 1)].

matches_where(_Row, [], _Params, _Idx) ->
    true;
matches_where(Row, Tokens, Params, StartIdx) ->
    OrGroups = split_top_level_keyword(Tokens, <<"OR">>),
    eval_or_groups(OrGroups, Row, Params, StartIdx).

eval_or_groups([], _Row, _Params, _Idx) ->
    false;
eval_or_groups([Group | Rest], Row, Params, Idx) ->
    {Matched, NextIdx} = eval_and_group(Group, Row, Params, Idx),
    case Matched of
        true -> true;
        false -> eval_or_groups(Rest, Row, Params, NextIdx)
    end.

eval_and_group(Tokens, Row, Params, StartIdx) ->
    AndClauses = split_top_level_keyword(Tokens, <<"AND">>),
    lists:foldl(
        fun(Clause, {AccOk, Idx}) ->
            {CondOk, NextIdx} = eval_condition(Clause, Row, Params, Idx),
            {AccOk andalso CondOk, NextIdx}
        end,
        {true, StartIdx},
        AndClauses
    ).

eval_condition([{word, Col}, {word, IsKw}, {word, NullKw}], Row, _Params, Idx) ->
    case {string:uppercase(IsKw), string:uppercase(NullKw)} of
        {<<"IS">>, <<"NULL">>} -> {maps:get(norm_ident(Col), Row, null) =:= null, Idx};
        _ -> {false, Idx}
    end;
eval_condition([{word, Col}, {word, IsKw}, {word, NotKw}, {word, NullKw}], Row, _Params, Idx) ->
    case {string:uppercase(IsKw), string:uppercase(NotKw), string:uppercase(NullKw)} of
        {<<"IS">>, <<"NOT">>, <<"NULL">>} -> {maps:get(norm_ident(Col), Row, null) =/= null, Idx};
        _ -> {false, Idx}
    end;
eval_condition([{word, Col}, {op, Op}, ValTok], Row, Params, Idx) ->
    Left = maps:get(norm_ident(Col), Row, null),
    {Right, NextIdx} = eval_value_token(ValTok, Params, Idx, Row),
    {compare_sql(Op, Left, Right), NextIdx};
eval_condition([{word, Col}, {word, LikeKw}, ValTok], Row, Params, Idx) ->
    case string:uppercase(LikeKw) of
        <<"LIKE">> ->
            Left = workerd_rpc_config:to_binary(maps:get(norm_ident(Col), Row, <<>>)),
            {Right, NextIdx} = eval_value_token(ValTok, Params, Idx, Row),
            {sql_like_match(Left, workerd_rpc_config:to_binary(Right)), NextIdx};
        _ ->
            {false, Idx}
    end;
eval_condition(_, _Row, _Params, Idx) ->
    {true, Idx}.

compare_sql(<<"=">>, A, B) -> A =:= B;
compare_sql(<<"!=">>, A, B) -> A =/= B;
compare_sql(<<"<>">>, A, B) -> A =/= B;
compare_sql(<<"<">>, A, B) -> A =/= null andalso B =/= null andalso A < B;
compare_sql(<<"<=">>, A, B) -> A =/= null andalso B =/= null andalso A =< B;
compare_sql(<<">">>, A, B) -> A =/= null andalso B =/= null andalso A > B;
compare_sql(<<">=">>, A, B) -> A =/= null andalso B =/= null andalso A >= B;
compare_sql(_, _, _) -> false.

sql_like_match(Subject, Pattern) ->
    %% Convert SQL % and _ wildcards to regex
    Escaped = lists:flatten([
        case C of
            $% -> ".*";
            $_ -> ".";
            C when C =:= $. orelse C =:= $^ orelse C =:= $$ orelse C =:= $* orelse
                   C =:= $+ orelse C =:= $? orelse C =:= $( orelse C =:= $) orelse
                   C =:= $[ orelse C =:= $] orelse C =:= ${ orelse C =:= $} orelse
                   C =:= $| orelse C =:= $\\ ->
                [$\\, C];
            _ -> [C]
        end
        || C <- binary_to_list(Pattern)
    ]),
    case re:run(Subject, "^" ++ Escaped ++ "$", [caseless]) of
        {match, _} -> true;
        nomatch -> false
    end.

order_rows(Rows, []) ->
    Rows;
order_rows(Rows, [{word, Col} | Rest]) ->
    ColName = norm_ident(Col),
    Dir = case Rest of
        [{word, D} | _] ->
            case string:uppercase(D) of
                <<"DESC">> -> desc;
                _ -> asc
            end;
        _ -> asc
    end,
    lists:sort(
        fun(A, B) ->
            VA = maps:get(ColName, A, null),
            VB = maps:get(ColName, B, null),
            case Dir of
                asc -> VA =< VB;
                desc -> VA >= VB
            end
        end,
        Rows
    );
order_rows(Rows, _) ->
    Rows.

apply_limit_offset(Rows, undefined, 0) ->
    Rows;
apply_limit_offset(Rows, Limit, Offset) ->
    Dropped = case Offset > 0 andalso Offset < length(Rows) of
        true -> lists:nthtail(Offset, Rows);
        false when Offset >= length(Rows) -> [];
        false -> Rows
    end,
    case Limit of
        undefined -> Dropped;
        L -> lists:sublist(Dropped, max(0, L))
    end.

project_rows([{op, <<"*">>}], _SchemaCols, Rows) ->
    Rows;
project_rows(SelectTokens, SchemaCols, Rows) ->
    Parts = split_top_level_commas(SelectTokens, 0, [], []),
    case Parts of
        [[{word, Fn}, lparen, {op, <<"*">>}, rparen | AliasRest]] ->
            case string:uppercase(Fn) of
                <<"COUNT">> ->
                    Alias = extract_alias(AliasRest, <<"COUNT(*)">>),
                    [#{Alias => length(Rows)}];
                _ ->
                    Rows
            end;
        _ ->
            Cols = lists:map(
                fun
                    ([{word, C}, {word, AsKw}, {word, Alias}]) ->
                        case string:uppercase(AsKw) of
                            <<"AS">> -> {norm_ident(C), norm_ident(Alias)};
                            _ -> {norm_ident(C), norm_ident(C)}
                        end;
                    ([{word, C}]) ->
                        {norm_ident(C), norm_ident(C)};
                    (_) ->
                        {<<"*">>, <<"*">>}
                end,
                Parts
            ),
            case lists:member({<<"*">>, <<"*">>}, Cols) of
                true ->
                    Rows;
                false ->
                    [
                        maps:from_list([
                            {OutName, maps:get(SrcCol, Row, null)}
                            || {SrcCol, OutName} <- Cols,
                            lists:member(SrcCol, SchemaCols) orelse maps:is_key(SrcCol, Row)
                        ])
                        || Row <- Rows
                    ]
            end
    end.

extract_alias([{word, AsKw}, {word, Alias} | _], Default) ->
    case string:uppercase(AsKw) of
        <<"AS">> -> norm_ident(Alias);
        _ -> Default
    end;
extract_alias(_, Default) ->
    Default.

apply_assignments([], Row, _Params, _Idx) ->
    Row;
apply_assignments([Assign | Rest], Row, Params, Idx) ->
    case Assign of
        [{word, Col}, {op, <<"=">>} | ExprToks] ->
            {Val, NextIdx} = eval_assignment_expr(ExprToks, Params, Idx, Row),
            apply_assignments(Rest, Row#{norm_ident(Col) => Val}, Params, NextIdx);
        _ ->
            apply_assignments(Rest, Row, Params, Idx)
    end.

eval_assignment_expr([Tok], Params, Idx, Row) ->
    eval_value_token(Tok, Params, Idx, Row);
eval_assignment_expr([LeftTok, {op, Op}, RightTok], Params, Idx, Row) ->
    {L, Idx1} = eval_value_token(LeftTok, Params, Idx, Row),
    {R, Idx2} = eval_value_token(RightTok, Params, Idx1, Row),
    Val = case {Op, L, R} of
        {<<"+">>, A, B} when is_number(A), is_number(B) -> A + B;
        {<<"-">>, A, B} when is_number(A), is_number(B) -> A - B;
        {<<"*">>, A, B} when is_number(A), is_number(B) -> A * B;
        _ -> L
    end,
    {Val, Idx2};
eval_assignment_expr([Tok | _], Params, Idx, Row) ->
    eval_value_token(Tok, Params, Idx, Row).

eval_expr_list([], _Params, Idx, _Row) ->
    {[], Idx};
eval_expr_list([[Tok] | Rest], Params, Idx, Row) ->
    {V, Idx1} = eval_value_token(Tok, Params, Idx, Row),
    {More, Idx2} = eval_expr_list(Rest, Params, Idx1, Row),
    {[V | More], Idx2};
eval_expr_list([Expr | Rest], Params, Idx, Row) ->
    {V, Idx1} = eval_assignment_expr(Expr, Params, Idx, Row),
    {More, Idx2} = eval_expr_list(Rest, Params, Idx1, Row),
    {[V | More], Idx2}.

eval_value_token(placeholder, Params, Idx, _Row) ->
    Val = case Idx =< length(Params) of
        true -> lists:nth(Idx, Params);
        false -> null
    end,
    {Val, Idx + 1};
eval_value_token({pos_placeholder, N}, Params, Idx, _Row) ->
    Val = case N >= 1 andalso N =< length(Params) of
        true -> lists:nth(N, Params);
        false -> null
    end,
    {Val, max(Idx, N + 1)};
eval_value_token({str, S}, _Params, Idx, _Row) ->
    {S, Idx};
eval_value_token({num, N}, _Params, Idx, _Row) ->
    {N, Idx};
eval_value_token({word, W}, _Params, Idx, Row) ->
    case string:uppercase(W) of
        <<"NULL">> -> {null, Idx};
        <<"TRUE">> -> {true, Idx};
        <<"FALSE">> -> {false, Idx};
        _ ->
            Col = norm_ident(W),
            case maps:is_key(Col, Row) of
                true -> {maps:get(Col, Row), Idx};
                false -> {W, Idx}
            end
    end;
eval_value_token(_, _Params, Idx, _Row) ->
    {null, Idx}.

count_placeholders(Tokens) ->
    length([T || T <- Tokens, T =:= placeholder]).

%%%===================================================================
%%% SQL Tokenizer & Statement Splitter
%%%===================================================================

split_sql_statements(Bin) ->
    split_stmts(Bin, false, <<>>, []).

split_stmts(<<>>, _InStr, Cur, Acc) ->
    Trimmed = string:trim(Cur),
    List = case Trimmed of
        <<>> -> Acc;
        _ -> [Trimmed | Acc]
    end,
    lists:reverse(List);
split_stmts(<<"''", Rest/binary>>, true, Cur, Acc) ->
    split_stmts(Rest, true, <<Cur/binary, "''">>, Acc);
split_stmts(<<"'", Rest/binary>>, InStr, Cur, Acc) ->
    split_stmts(Rest, not InStr, <<Cur/binary, "'">>, Acc);
split_stmts(<<";", Rest/binary>>, false, Cur, Acc) ->
    Trimmed = string:trim(Cur),
    NextAcc = case Trimmed of
        <<>> -> Acc;
        _ -> [Trimmed | Acc]
    end,
    split_stmts(Rest, false, <<>>, NextAcc);
split_stmts(<<C, Rest/binary>>, InStr, Cur, Acc) ->
    split_stmts(Rest, InStr, <<Cur/binary, C>>, Acc).

strip_trailing_semicolon(Bin) ->
    string:trim(Bin, trailing, ";").

tokenize(Bin) ->
    tokenize(Bin, []).

tokenize(<<>>, Acc) ->
    lists:reverse(Acc);
tokenize(<<C, Rest/binary>>, Acc) when C =:= $\s; C =:= $\t; C =:= $\r; C =:= $\n ->
    tokenize(Rest, Acc);
tokenize(<<"(", Rest/binary>>, Acc) ->
    tokenize(Rest, [lparen | Acc]);
tokenize(<<")", Rest/binary>>, Acc) ->
    tokenize(Rest, [rparen | Acc]);
tokenize(<<",", Rest/binary>>, Acc) ->
    tokenize(Rest, [comma | Acc]);
tokenize(<<"?", Rest/binary>>, Acc) ->
    {Digits, After} = take_digits(Rest, <<>>),
    case Digits of
        <<>> -> tokenize(After, [placeholder | Acc]);
        _ -> tokenize(After, [{pos_placeholder, binary_to_integer(Digits)} | Acc])
    end;
tokenize(<<"<=", Rest/binary>>, Acc) -> tokenize(Rest, [{op, <<"<=">>} | Acc]);
tokenize(<<">=", Rest/binary>>, Acc) -> tokenize(Rest, [{op, <<">=">>} | Acc]);
tokenize(<<"!=", Rest/binary>>, Acc) -> tokenize(Rest, [{op, <<"!=">>} | Acc]);
tokenize(<<"<>", Rest/binary>>, Acc) -> tokenize(Rest, [{op, <<"<>">>} | Acc]);
tokenize(<<C, Rest/binary>>, Acc) when C =:= $=; C =:= $<; C =:= $>; C =:= $*; C =:= $+ ->
    tokenize(Rest, [{op, <<C>>} | Acc]);
tokenize(<<"-", D, Rest/binary>>, Acc) when D >= $0, D =< $9 ->
    {Num, After} = take_number(<<D, Rest/binary>>, <<"-">>),
    tokenize(After, [{num, Num} | Acc]);
tokenize(<<"-", Rest/binary>>, Acc) ->
    tokenize(Rest, [{op, <<"-">>} | Acc]);
tokenize(<<"'", Rest/binary>>, Acc) ->
    {Str, After} = take_quoted(Rest, $', <<>>),
    tokenize(After, [{str, Str} | Acc]);
tokenize(<<"\"", Rest/binary>>, Acc) ->
    {Ident, After} = take_quoted(Rest, $", <<>>),
    tokenize(After, [{word, Ident} | Acc]);
tokenize(<<"`", Rest/binary>>, Acc) ->
    {Ident, After} = take_quoted(Rest, $`, <<>>),
    tokenize(After, [{word, Ident} | Acc]);
tokenize(<<D, _/binary>> = Bin, Acc) when D >= $0, D =< $9 ->
    {Num, After} = take_number(Bin, <<>>),
    tokenize(After, [{num, Num} | Acc]);
tokenize(Bin, Acc) ->
    {Word, After} = take_word(Bin, <<>>),
    case Word of
        <<>> ->
            <<_, Skip/binary>> = Bin,
            tokenize(Skip, Acc);
        _ ->
            tokenize(After, [{word, Word} | Acc])
    end.

take_quoted(<<>>, _Q, Acc) ->
    {Acc, <<>>};
take_quoted(<<Q, Q, Rest/binary>>, Q, Acc) ->
    take_quoted(Rest, Q, <<Acc/binary, Q>>);
take_quoted(<<Q, Rest/binary>>, Q, Acc) ->
    {Acc, Rest};
take_quoted(<<C, Rest/binary>>, Q, Acc) ->
    take_quoted(Rest, Q, <<Acc/binary, C>>).

take_digits(<<D, Rest/binary>>, Acc) when D >= $0, D =< $9 ->
    take_digits(Rest, <<Acc/binary, D>>);
take_digits(Rest, Acc) ->
    {Acc, Rest}.

take_number(Bin, Prefix) ->
    {IntPart, Rest1} = take_digits(Bin, <<>>),
    case Rest1 of
        <<".", D, Rest2/binary>> when D >= $0, D =< $9 ->
            {FracPart, Rest3} = take_digits(<<D, Rest2/binary>>, <<>>),
            FloatBin = <<Prefix/binary, IntPart/binary, ".", FracPart/binary>>,
            {binary_to_float(FloatBin), Rest3};
        _ ->
            IntBin = <<Prefix/binary, IntPart/binary>>,
            {binary_to_integer(IntBin), Rest1}
    end.

take_word(<<C, Rest/binary>>, Acc) when
    (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse
    (C >= $0 andalso C =< $9) orelse C =:= $_ orelse C =:= $.
->
    take_word(Rest, <<Acc/binary, C>>);
take_word(Rest, Acc) ->
    {Acc, Rest}.

norm_ident(Bin) ->
    string:trim(Bin).

take_until_matching_rparen([], _Depth, Acc) ->
    lists:reverse(Acc);
take_until_matching_rparen([rparen | _], 0, Acc) ->
    lists:reverse(Acc);
take_until_matching_rparen([lparen | Rest], Depth, Acc) ->
    take_until_matching_rparen(Rest, Depth + 1, [lparen | Acc]);
take_until_matching_rparen([rparen | Rest], Depth, Acc) ->
    take_until_matching_rparen(Rest, Depth - 1, [rparen | Acc]);
take_until_matching_rparen([Tok | Rest], Depth, Acc) ->
    take_until_matching_rparen(Rest, Depth, [Tok | Acc]).

extract_paren_group(Tokens) ->
    extract_paren_group(Tokens, 0, []).

extract_paren_group([], _Depth, Acc) ->
    {lists:reverse(Acc), []};
extract_paren_group([rparen | Rest], 0, Acc) ->
    {lists:reverse(Acc), Rest};
extract_paren_group([lparen | Rest], Depth, Acc) ->
    extract_paren_group(Rest, Depth + 1, [lparen | Acc]);
extract_paren_group([rparen | Rest], Depth, Acc) ->
    extract_paren_group(Rest, Depth - 1, [rparen | Acc]);
extract_paren_group([Tok | Rest], Depth, Acc) ->
    extract_paren_group(Rest, Depth, [Tok | Acc]).

split_top_level_commas([], _Depth, Cur, Acc) ->
    lists:reverse(case Cur of [] -> Acc; _ -> [lists:reverse(Cur) | Acc] end);
split_top_level_commas([comma | Rest], 0, Cur, Acc) ->
    split_top_level_commas(Rest, 0, [], [lists:reverse(Cur) | Acc]);
split_top_level_commas([lparen | Rest], Depth, Cur, Acc) ->
    split_top_level_commas(Rest, Depth + 1, [lparen | Cur], Acc);
split_top_level_commas([rparen | Rest], Depth, Cur, Acc) ->
    split_top_level_commas(Rest, max(0, Depth - 1), [rparen | Cur], Acc);
split_top_level_commas([Tok | Rest], Depth, Cur, Acc) ->
    split_top_level_commas(Rest, Depth, [Tok | Cur], Acc).

split_keyword(Tokens, Keyword) ->
    split_keyword(Tokens, Keyword, 0, []).

split_keyword([], _Keyword, _Depth, _Acc) ->
    not_found;
split_keyword([{word, W} | Rest], Keyword, 0, Acc) ->
    case string:uppercase(W) =:= Keyword of
        true -> {lists:reverse(Acc), Rest};
        false -> split_keyword(Rest, Keyword, 0, [{word, W} | Acc])
    end;
split_keyword([lparen | Rest], Keyword, Depth, Acc) ->
    split_keyword(Rest, Keyword, Depth + 1, [lparen | Acc]);
split_keyword([rparen | Rest], Keyword, Depth, Acc) ->
    split_keyword(Rest, Keyword, max(0, Depth - 1), [rparen | Acc]);
split_keyword([Tok | Rest], Keyword, Depth, Acc) ->
    split_keyword(Rest, Keyword, Depth, [Tok | Acc]).

split_top_level_keyword(Tokens, Keyword) ->
    split_tlk(Tokens, Keyword, 0, [], []).

split_tlk([], _Kw, _Depth, Cur, Acc) ->
    lists:reverse(case Cur of [] -> Acc; _ -> [lists:reverse(Cur) | Acc] end);
split_tlk([{word, W} | Rest], Kw, 0, Cur, Acc) ->
    case string:uppercase(W) =:= Kw of
        true -> split_tlk(Rest, Kw, 0, [], [lists:reverse(Cur) | Acc]);
        false -> split_tlk(Rest, Kw, 0, [{word, W} | Cur], Acc)
    end;
split_tlk([lparen | Rest], Kw, Depth, Cur, Acc) ->
    split_tlk(Rest, Kw, Depth + 1, [lparen | Cur], Acc);
split_tlk([rparen | Rest], Kw, Depth, Cur, Acc) ->
    split_tlk(Rest, Kw, max(0, Depth - 1), [rparen | Cur], Acc);
split_tlk([Tok | Rest], Kw, Depth, Cur, Acc) ->
    split_tlk(Rest, Kw, Depth, [Tok | Cur], Acc).
