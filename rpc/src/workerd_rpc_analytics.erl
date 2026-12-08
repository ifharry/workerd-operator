-module(workerd_rpc_analytics).
-behaviour(gen_server).

-export([
    start_link/0,
    write_data_point/2,
    query/2,
    datasets/0
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-define(POINTS_TAB, workerd_rpc_analytics_pts).
-define(DATASETS_TAB, workerd_rpc_analytics_sets).
-define(MAX_POINTS_PER_DATASET, 10000).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

write_data_point(Dataset, PointMap) when is_map(PointMap) ->
    gen_server:call(?MODULE, {write, workerd_rpc_config:to_binary(Dataset), PointMap}).

query(Dataset, Opts) when is_map(Opts) ->
    Ds = workerd_rpc_config:to_binary(Dataset),
    Limit = max(1, workerd_rpc_config:to_integer(maps:get(<<"limit">>, Opts, 100), 100)),
    IndexFilter = workerd_rpc_config:to_binary(maps:get(<<"index">>, Opts, <<>>)),
    SinceMs = workerd_rpc_config:to_integer(maps:get(<<"since_ms">>, Opts, 0), 0),
    Items = ets:match_object(?POINTS_TAB, {{Ds, '_'}, '_'}),
    Sorted = lists:sort(fun({{_, S1}, _}, {{_, S2}, _}) -> S1 =< S2 end, Items),
    Filtered = [
        Pt || {_, Pt} <- Sorted,
        maps:get(<<"timestamp_ms">>, Pt, 0) >= SinceMs,
        IndexFilter =:= <<>> orelse lists:member(IndexFilter, maps:get(<<"indexes">>, Pt, []))
    ],
    Len = length(Filtered),
    Result = case Len > Limit of
        true -> lists:nthtail(Len - Limit, Filtered);
        false -> Filtered
    end,
    {ok, #{
        <<"dataset">> => Ds,
        <<"rows">> => length(Result),
        <<"data">> => Result
    }}.

datasets() ->
    lists:sort([D || {D, _} <- ets:tab2list(?DATASETS_TAB)]).

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init([]) ->
    ets:new(?POINTS_TAB, [named_table, ordered_set, protected, {read_concurrency, true}]),
    ets:new(?DATASETS_TAB, [named_table, set, protected, {read_concurrency, true}]),
    {ok, #{}}.

handle_call({write, Ds, PointMap}, _From, State) ->
    Now = erlang:system_time(millisecond),
    Seq = erlang:unique_integer([monotonic, positive]),
    Blobs = ensure_list(maps:get(<<"blobs">>, PointMap, [])),
    Doubles = ensure_list(maps:get(<<"doubles">>, PointMap, [])),
    Indexes = [workerd_rpc_config:to_binary(I) || I <- ensure_list(maps:get(<<"indexes">>, PointMap, []))],
    Point = #{
        <<"seq">> => Seq,
        <<"dataset">> => Ds,
        <<"timestamp_ms">> => maps:get(<<"timestamp_ms">>, PointMap, Now),
        <<"blobs">> => Blobs,
        <<"doubles">> => Doubles,
        <<"indexes">> => Indexes
    },
    ets:insert(?POINTS_TAB, {{Ds, Seq}, Point}),
    _ = ets:update_counter(?DATASETS_TAB, Ds, {2, 1}, {Ds, 0}),
    trim_dataset(Ds),
    {reply, {ok, #{<<"written">> => true, <<"seq">> => Seq}}, State};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

ensure_list(L) when is_list(L) -> L;
ensure_list(_) -> [].

trim_dataset(Ds) ->
    case ets:lookup(?DATASETS_TAB, Ds) of
        [{_, Count}] when Count > ?MAX_POINTS_PER_DATASET ->
            Items = ets:match_object(?POINTS_TAB, {{Ds, '_'}, '_'}),
            Sorted = lists:sort(fun({{_, S1}, _}, {{_, S2}, _}) -> S1 =< S2 end, Items),
            Drop = lists:sublist(Sorted, length(Sorted) - ?MAX_POINTS_PER_DATASET),
            lists:foreach(fun({K, _}) -> ets:delete(?POINTS_TAB, K) end, Drop),
            ets:insert(?DATASETS_TAB, {Ds, ?MAX_POINTS_PER_DATASET});
        _ ->
            ok
    end.
