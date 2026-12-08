-module(workerd_rpc_hyperdrive).
-behaviour(gen_server).

-export([
    start_link/0,
    upsert/2,
    get/1,
    delete/1,
    list/0
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-define(HD_TAB, workerd_rpc_hyperdrive_cfgs).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

upsert(Id, ConfigMap) when is_map(ConfigMap) ->
    gen_server:call(?MODULE, {upsert, workerd_rpc_config:to_binary(Id), ConfigMap}).

get(Id) ->
    case ets:lookup(?HD_TAB, workerd_rpc_config:to_binary(Id)) of
        [{_, Cfg}] -> {ok, Cfg};
        [] -> {error, not_found}
    end.

delete(Id) ->
    gen_server:call(?MODULE, {delete, workerd_rpc_config:to_binary(Id)}).

list() ->
    All = [Cfg || {_Id, Cfg} <- ets:tab2list(?HD_TAB)],
    lists:sort(fun(A, B) -> maps:get(<<"id">>, A) =< maps:get(<<"id">>, B) end, All).

init([]) ->
    ets:new(?HD_TAB, [named_table, set, protected, {read_concurrency, true}]),
    {ok, #{}}.

handle_call({upsert, Id, ConfigMap}, _From, State) ->
    Normalized = normalize_config(Id, ConfigMap),
    ets:insert(?HD_TAB, {Id, Normalized}),
    {reply, {ok, Normalized}, State};

handle_call({delete, Id}, _From, State) ->
    ets:delete(?HD_TAB, Id),
    {reply, ok, State};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

normalize_config(Id, M) ->
    ConnStr = workerd_rpc_config:to_binary(
        maps:get(<<"connectionString">>, M, maps:get(<<"connection_string">>, M, <<>>))
    ),
    Parsed = parse_conn_string(ConnStr),
    Scheme = workerd_rpc_config:to_binary(maps:get(<<"scheme">>, M, maps:get(scheme, Parsed, <<"postgres">>))),
    Host = workerd_rpc_config:to_binary(maps:get(<<"host">>, M, maps:get(host, Parsed, <<"localhost">>))),
    Port = workerd_rpc_config:to_integer(maps:get(<<"port">>, M, maps:get(port, Parsed, 5432)), 5432),
    User = workerd_rpc_config:to_binary(maps:get(<<"user">>, M, maps:get(user, Parsed, <<>>))),
    Password = workerd_rpc_config:to_binary(maps:get(<<"password">>, M, maps:get(password, Parsed, <<>>))),
    Database = workerd_rpc_config:to_binary(maps:get(<<"database">>, M, maps:get(database, Parsed, <<>>))),
    #{
        <<"id">> => Id,
        <<"connectionString">> => ConnStr,
        <<"scheme">> => Scheme,
        <<"host">> => Host,
        <<"port">> => Port,
        <<"user">> => User,
        <<"password">> => Password,
        <<"database">> => Database
    }.

parse_conn_string(<<>>) ->
    #{};
parse_conn_string(Bin) ->
    case uri_string:parse(binary_to_list(Bin)) of
        #{scheme := Scheme} = P ->
            {User, Pass} = case maps:get(userinfo, P, "") of
                "" -> {<<>>, <<>>};
                UI ->
                    case string:split(UI, ":") of
                        [U, Pw] -> {list_to_binary(U), list_to_binary(Pw)};
                        [U] -> {list_to_binary(U), <<>>}
                    end
            end,
            Db = case maps:get(path, P, "") of
                "/" ++ Rest -> list_to_binary(Rest);
                Other -> list_to_binary(Other)
            end,
            #{
                scheme => list_to_binary(Scheme),
                host => list_to_binary(maps:get(host, P, "localhost")),
                port => maps:get(port, P, 5432),
                user => User,
                password => Pass,
                database => Db
            };
        _ ->
            #{}
    end.
