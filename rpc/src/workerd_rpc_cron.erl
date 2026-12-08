-module(workerd_rpc_cron).
-behaviour(gen_server).

-export([
    start_link/0,
    upsert/4,
    delete/1,
    list/0,
    trigger/2,
    matches_cron/2
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-define(PG_SCOPE, workerd_rpc_pg).
-define(CRON_TAB, workerd_rpc_crons).
-define(TICK_MS, 1000).

-record(state, {
    tick_ref :: reference() | undefined
}).

%%%===================================================================
%%% Public API
%%%===================================================================

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

upsert(Worker, Namespace, Crons, TargetUrl) when is_list(Crons) ->
    gen_server:call(?MODULE, {
        upsert,
        workerd_rpc_config:to_binary(Worker),
        workerd_rpc_config:to_binary(Namespace),
        [workerd_rpc_config:to_binary(C) || C <- Crons],
        workerd_rpc_config:to_binary(TargetUrl)
    }).

delete(Worker) ->
    gen_server:call(?MODULE, {delete, workerd_rpc_config:to_binary(Worker)}).

list() ->
    All = [Spec || {_W, Spec} <- ets:tab2list(?CRON_TAB)],
    lists:sort(fun(A, B) -> maps:get(<<"worker">>, A) =< maps:get(<<"worker">>, B) end, All).

trigger(Worker, CronExpr) ->
    gen_server:call(?MODULE, {trigger, workerd_rpc_config:to_binary(Worker), workerd_rpc_config:to_binary(CronExpr)}).

%%%===================================================================
%%% Standard 5-Field Cron Matcher (min hour dom month dow)
%%%===================================================================

matches_cron(ExprBin, {{Y, Mo, D}, {H, Mi, _S}}) ->
    Parts = [P || P <- binary:split(string:trim(ExprBin), <<" ">>, [global]), P =/= <<>>],
    case Parts of
        [MinF, HourF, DomF, MonF, DowF] ->
            Dow = calendar:day_of_the_week(Y, Mo, D) rem 7, %% 0 = Sunday, 1..6 = Mon..Sat
            match_field(MinF, Mi, 0, 59)
            andalso match_field(HourF, H, 0, 23)
            andalso match_field(DomF, D, 1, 31)
            andalso match_field(MonF, Mo, 1, 12)
            andalso (match_field(DowF, Dow, 0, 7) orelse (Dow =:= 0 andalso match_field(DowF, 7, 0, 7)));
        _ ->
            false
    end.

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init([]) ->
    ets:new(?CRON_TAB, [named_table, set, protected, {read_concurrency, true}]),
    Ref = erlang:send_after(?TICK_MS, self(), tick),
    {ok, #state{tick_ref = Ref}}.

handle_call({upsert, Worker, Namespace, Crons, TargetUrl}, _From, State) ->
    Spec = #{
        <<"worker">> => Worker,
        <<"namespace">> => Namespace,
        <<"crons">> => Crons,
        <<"target_url">> => TargetUrl,
        <<"last_fired_minute">> => undefined,
        <<"last_fired_ms">> => 0
    },
    ets:insert(?CRON_TAB, {Worker, Spec}),
    {reply, {ok, Spec}, State};

handle_call({delete, Worker}, _From, State) ->
    ets:delete(?CRON_TAB, Worker),
    {reply, ok, State};

handle_call({trigger, Worker, CronExpr}, _From, State) ->
    NowMs = erlang:system_time(millisecond),
    TargetUrl = case ets:lookup(?CRON_TAB, Worker) of
        [{_, Spec}] ->
            ets:insert(?CRON_TAB, {Worker, Spec#{<<"last_fired_ms">> => NowMs}}),
            maps:get(<<"target_url">>, Spec, <<>>);
        [] ->
            <<>>
    end,
    Res = dispatch_cron(Worker, CronExpr, TargetUrl, NowMs),
    {reply, {ok, #{<<"triggered">> => true, <<"worker">> => Worker, <<"cron">> => CronExpr, <<"scheduled_time">> => NowMs, <<"delivery">> => Res}}, State};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(tick, State) ->
    Ref = erlang:send_after(?TICK_MS, self(), tick),
    case workerd_rpc_leader:is_local_leader() of
        true ->
            NowMs = erlang:system_time(millisecond),
            DateTime = calendar:universal_time(),
            MinuteBucket = NowMs div 60000,
            lists:foreach(
                fun({Worker, Spec}) ->
                    case maps:get(<<"last_fired_minute">>, Spec, undefined) =:= MinuteBucket of
                        true ->
                            ok;
                        false ->
                            Matched = [C || C <- maps:get(<<"crons">>, Spec, []), matches_cron(C, DateTime)],
                            case Matched of
                                [] ->
                                    ok;
                                _ ->
                                    ets:insert(?CRON_TAB, {Worker, Spec#{
                                        <<"last_fired_minute">> => MinuteBucket,
                                        <<"last_fired_ms">> => NowMs
                                    }}),
                                    TargetUrl = maps:get(<<"target_url">>, Spec, <<>>),
                                    lists:foreach(
                                        fun(CronExpr) ->
                                            spawn(fun() -> dispatch_cron(Worker, CronExpr, TargetUrl, NowMs) end)
                                        end,
                                        Matched
                                    )
                            end
                    end
                end,
                ets:tab2list(?CRON_TAB)
            );
        false ->
            ok
    end,
    {noreply, State#state{tick_ref = Ref}};

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

%%%===================================================================
%%% Cron Dispatch & Expression Helpers
%%%===================================================================

dispatch_cron(Worker, CronExpr, ExplicitUrl, NowMs) ->
    notify_pg({cron, Worker}, {cron_fired, Worker, CronExpr, NowMs}),
    Url = resolve_target_url(Worker, ExplicitUrl),
    case Url of
        <<>> ->
            <<"no_target">>;
        _ ->
            Payload = workerd_rpc_config:json_encode(#{
                <<"cron">> => CronExpr,
                <<"scheduledTime">> => NowMs
            }),
            Headers = [{"content-type", "application/json"}, {"x-workerd-cron", binary_to_list(CronExpr)}],
            case httpc:request(post, {binary_to_list(Url), Headers, "application/json", Payload}, [{timeout, 5000}], [{body_format, binary}]) of
                {ok, {{_, Status, _}, _, _}} when Status >= 200, Status < 300 ->
                    <<"ok">>;
                {ok, {{_, Status, _}, _, _}} ->
                    <<"http_", (integer_to_binary(Status))/binary>>;
                {error, _Reason} ->
                    <<"error">>
            end
    end.

resolve_target_url(_Worker, Url) when Url =/= <<>> ->
    Url;
resolve_target_url(Worker, <<>>) ->
    case workerd_rpc_registry:route_resolve(Worker) of
        {ok, Route} ->
            Base = string:trim(maps:get(<<"service_url">>, Route, <<>>), trailing, "/"),
            case Base of
                <<>> -> <<>>;
                _ -> <<Base/binary, "/__workerd_cron">>
            end;
        _ ->
            <<>>
    end.

notify_pg(Group, Msg) ->
    try pg:get_members(?PG_SCOPE, Group) of
        Members -> lists:foreach(fun(Pid) -> Pid ! Msg end, Members)
    catch
        _:_ -> ok
    end.

match_field(<<"*">>, _Val, _Min, _Max) ->
    true;
match_field(Field, Val, Min, Max) ->
    Items = binary:split(Field, <<",">>, [global]),
    lists:any(fun(Item) -> match_item(Item, Val, Min, Max) end, Items).

match_item(Item, Val, Min, Max) ->
    case binary:split(Item, <<"/">>) of
        [RangePart, StepBin] ->
            Step = workerd_rpc_config:to_integer(StepBin, 0),
            Step > 0 andalso match_range_step(RangePart, Val, Step, Min, Max);
        [SingleOrRange] ->
            match_range_step(SingleOrRange, Val, 1, Min, Max)
    end.

match_range_step(<<"*">>, Val, Step, Min, Max) ->
    Val >= Min andalso Val =< Max andalso ((Val - Min) rem Step =:= 0);
match_range_step(Part, Val, Step, Min, Max) ->
    case binary:split(Part, <<"-">>) of
        [StartBin, EndBin] ->
            Start = workerd_rpc_config:to_integer(StartBin, -1),
            End = workerd_rpc_config:to_integer(EndBin, -1),
            Start >= Min andalso End =< Max andalso Val >= Start andalso Val =< End
            andalso ((Val - Start) rem Step =:= 0);
        [ExactBin] ->
            Exact = workerd_rpc_config:to_integer(ExactBin, -1),
            Exact =:= Val
    end.
