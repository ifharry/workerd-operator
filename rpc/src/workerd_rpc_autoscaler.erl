-module(workerd_rpc_autoscaler).
-behaviour(gen_server).

-export([
    start_link/0,
    set_policy/2,
    get_policy/1,
    status/1,
    status_all/0,
    record_request/2,
    record_event/2,
    report_metrics/2,
    get_metrics/1,
    delete_worker/1,
    %% Pure calculation helpers (also useful for unit testing)
    default_policy/0,
    percentiles/1
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-define(POLICY_TAB, workerd_rpc_scaling_policies).
-define(STATE_TAB, workerd_rpc_scaling_state).
-define(MAX_LATENCY_SAMPLES, 1024).
-define(MAX_SCALE_EVENTS, 50).
-define(MAX_SERIES_BUCKETS, 60).

%%%===================================================================
%%% Public API
%%%===================================================================

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

default_policy() ->
    #{
        <<"min_isolates">> => 1,
        <<"max_isolates">> => 10,
        <<"max_requests_per_isolate">> => 100,
        <<"scale_up_threshold_pct">> => 75,
        <<"scale_down_cooldown_seconds">> => 60,
        <<"target_concurrency">> => 0
    }.

set_policy(Worker, PolicyParams) when is_map(PolicyParams) ->
    W = norm_worker(Worker),
    gen_server:call(?MODULE, {set_policy, W, PolicyParams}).

get_policy(Worker) ->
    W = norm_worker(Worker),
    case ets:whereis(?POLICY_TAB) of
        undefined -> {ok, default_policy()};
        _ ->
            case ets:lookup(?POLICY_TAB, W) of
                [{_, Policy}] -> {ok, Policy};
                [] -> {ok, default_policy()}
            end
    end.

status(Worker) ->
    W = norm_worker(Worker),
    {ok, Policy} = get_policy(W),
    WState = lookup_worker_state(W, Policy),
    {ok, format_status(W, Policy, WState)}.

status_all() ->
    Workers0 = case {ets:whereis(?POLICY_TAB), ets:whereis(?STATE_TAB)} of
        {undefined, undefined} -> [];
        {_, _} ->
            PKeys = [W || {W, _} <- ets:tab2list(?POLICY_TAB)],
            SKeys = [W || {W, _} <- ets:tab2list(?STATE_TAB)],
            lists:usort(PKeys ++ SKeys)
    end,
    [begin {ok, S} = status(W), S end || W <- Workers0].

record_request(Worker, Params) when is_map(Params) ->
    W = norm_worker(Worker),
    gen_server:call(?MODULE, {record_request, W, Params}).

record_event(Worker, EventParams) when is_map(EventParams) ->
    W = norm_worker(Worker),
    gen_server:call(?MODULE, {record_event, W, EventParams}).

report_metrics(Worker, MetricsParams) when is_map(MetricsParams) ->
    W = norm_worker(Worker),
    gen_server:call(?MODULE, {report_metrics, W, MetricsParams}).

get_metrics(Worker) ->
    W = norm_worker(Worker),
    {ok, Policy} = get_policy(W),
    WState = lookup_worker_state(W, Policy),
    {ok, format_metrics(W, Policy, WState)}.

delete_worker(Worker) ->
    W = norm_worker(Worker),
    gen_server:call(?MODULE, {delete_worker, W}).

percentiles([]) ->
    {0.0, 0.0, 0.0};
percentiles(Samples) when is_list(Samples) ->
    Sorted = lists:sort(Samples),
    N = length(Sorted),
    P50 = nth_percentile(Sorted, N, 0.50),
    P95 = nth_percentile(Sorted, N, 0.95),
    P99 = nth_percentile(Sorted, N, 0.99),
    {round_2dp(P50), round_2dp(P95), round_2dp(P99)}.

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init([]) ->
    ets:new(?POLICY_TAB, [named_table, set, protected, {read_concurrency, true}]),
    ets:new(?STATE_TAB, [named_table, set, protected, {read_concurrency, true}]),
    {ok, #{}}.

handle_call({set_policy, Worker, Params}, _From, State) ->
    Existing = case ets:lookup(?POLICY_TAB, Worker) of
        [{_, P}] -> P;
        [] -> default_policy()
    end,
    Policy = normalize_policy(Params, Existing),
    ets:insert(?POLICY_TAB, {Worker, Policy}),
    NowMs = get_now_ms(Params),
    WState0 = lookup_worker_state(Worker, Policy),
    SyncActive = maps:get(<<"sync_active">>, Params, true) =/= false,
    WState1 = evaluate_scaling(WState0, Policy, NowMs, SyncActive),
    ets:insert(?STATE_TAB, {Worker, WState1}),
    StatusMap = format_status(Worker, Policy, WState1),
    {reply, {ok, #{<<"policy">> => Policy, <<"status">> => StatusMap}}, State};

handle_call({record_request, Worker, Params}, _From, State) ->
    {ok, Policy} = get_policy(Worker),
    NowMs = get_now_ms(Params),
    WState0 = lookup_worker_state(Worker, Policy),
    WState1 = apply_request_update(WState0, Params, NowMs),
    SyncActive = maps:get(<<"sync_active">>, Params, true) =/= false,
    WState2 = evaluate_scaling(WState1, Policy, NowMs, SyncActive),
    ets:insert(?STATE_TAB, {Worker, WState2}),
    {reply, {ok, format_status(Worker, Policy, WState2)}, State};

handle_call({record_event, Worker, EventParams}, _From, State) ->
    {ok, Policy} = get_policy(Worker),
    NowMs = get_now_ms(EventParams),
    WState0 = lookup_worker_state(Worker, Policy),
    FromIso = pick_int(EventParams, [<<"from_isolates">>, <<"fromIsolates">>], maps:get(active_isolates, WState0)),
    ToIso = pick_int(EventParams, [<<"to_isolates">>, <<"toIsolates">>], maps:get(desired_isolates, WState0)),
    InFlight = pick_int(EventParams, [<<"in_flight_requests">>, <<"inFlightRequests">>, <<"in_flight">>], maps:get(in_flight, WState0)),
    Reason = workerd_rpc_config:to_binary(maps:get(<<"reason">>, EventParams, <<"manual scale event">>)),
    UtilPct = pick_num(EventParams, [<<"utilization_pct">>, <<"utilizationPct">>], compute_utilization(InFlight, FromIso, Policy)),
    Event = make_scale_event(NowMs, FromIso, ToIso, Reason, InFlight, UtilPct),
    Events = append_bounded_event(Event, maps:get(scale_events, WState0)),
    WState1 = WState0#{
        active_isolates => ToIso,
        desired_isolates => ToIso,
        last_scale_time_ms => NowMs,
        scale_events => Events
    },
    ets:insert(?STATE_TAB, {Worker, WState1}),
    {reply, {ok, format_status(Worker, Policy, WState1)}, State};

handle_call({report_metrics, Worker, Params}, _From, State) ->
    {ok, Policy} = get_policy(Worker),
    NowMs = get_now_ms(Params),
    WState0 = lookup_worker_state(Worker, Policy),
    WState1 = apply_metrics_report(WState0, Params, NowMs),
    SyncActive = maps:get(<<"sync_active">>, Params, true) =/= false,
    WState2 = evaluate_scaling(WState1, Policy, NowMs, SyncActive),
    ets:insert(?STATE_TAB, {Worker, WState2}),
    {reply, {ok, format_metrics(Worker, Policy, WState2)}, State};

handle_call({delete_worker, Worker}, _From, State) ->
    ets:delete(?POLICY_TAB, Worker),
    ets:delete(?STATE_TAB, Worker),
    {reply, ok, State};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

%%%===================================================================
%%% Scaling Policy Normalization & Calculation
%%%===================================================================

normalize_policy(Params, Base) ->
    Min0 = pick_int(Params, [<<"min_isolates">>, <<"minIsolates">>], maps:get(<<"min_isolates">>, Base, 1)),
    Min = max(0, Min0),
    Max0 = pick_int(Params, [<<"max_isolates">>, <<"maxIsolates">>], maps:get(<<"max_isolates">>, Base, 10)),
    Max = max(max(1, Min), Max0),
    MaxReq0 = pick_int(Params, [<<"max_requests_per_isolate">>, <<"maxRequestsPerIsolate">>], maps:get(<<"max_requests_per_isolate">>, Base, 100)),
    MaxReq = max(1, MaxReq0),
    Thresh0 = pick_int(Params, [<<"scale_up_threshold_pct">>, <<"scaleUpThresholdPct">>], maps:get(<<"scale_up_threshold_pct">>, Base, 75)),
    Thresh = clamp(Thresh0, 10, 100),
    Cool0 = pick_int(Params, [<<"scale_down_cooldown_seconds">>, <<"scaleDownCooldownSeconds">>], maps:get(<<"scale_down_cooldown_seconds">>, Base, 60)),
    Cool = max(0, Cool0),
    Target0 = pick_int(Params, [<<"target_concurrency">>, <<"targetConcurrency">>], maps:get(<<"target_concurrency">>, Base, 0)),
    Target = max(0, Target0),
    #{
        <<"min_isolates">> => Min,
        <<"max_isolates">> => Max,
        <<"max_requests_per_isolate">> => MaxReq,
        <<"scale_up_threshold_pct">> => Thresh,
        <<"scale_down_cooldown_seconds">> => Cool,
        <<"target_concurrency">> => Target
    }.

lookup_worker_state(Worker, Policy) ->
    case ets:whereis(?STATE_TAB) of
        undefined ->
            initial_worker_state(Policy);
        _ ->
            case ets:lookup(?STATE_TAB, Worker) of
                [{_, S}] -> S;
                [] -> initial_worker_state(Policy)
            end
    end.

initial_worker_state(Policy) ->
    InitIso = maps:get(<<"min_isolates">>, Policy, 1),
    #{
        active_isolates => InitIso,
        desired_isolates => InitIso,
        in_flight => 0,
        total_requests => 0,
        error_count => 0,
        latencies => [],
        last_scale_time_ms => 0,
        scale_events => [],
        series => [],
        override_percentiles => undefined
    }.

apply_request_update(WState, Params, NowMs) ->
    Action = string:lowercase(workerd_rpc_config:to_binary(
        maps:get(<<"action">>, Params, maps:get(<<"event">>, Params, <<>>))
    )),
    Count = max(1, pick_int(Params, [<<"count">>, <<"delta">>], 1)),
    WState1 = case has_any_key(Params, [<<"active_isolates">>, <<"activeIsolates">>]) of
        true ->
            ActiveOverride = max(0, pick_int(Params, [<<"active_isolates">>, <<"activeIsolates">>], maps:get(active_isolates, WState))),
            WState#{active_isolates => ActiveOverride};
        false ->
            WState
    end,
    case Action of
        A when A =:= <<"start">>; A =:= <<"begin">> ->
            NewInFlight = maps:get(in_flight, WState1) + Count,
            WState1#{in_flight => NewInFlight};
        A when A =:= <<"end">>; A =:= <<"finish">>; A =:= <<"complete">> ->
            NewInFlight = max(0, maps:get(in_flight, WState1) - Count),
            record_completed_request(WState1#{in_flight => NewInFlight}, Params, Count, NowMs);
        _ ->
            %% Snapshot / single-shot request record mode
            WState2 = case has_any_key(Params, [<<"in_flight">>, <<"in_flight_requests">>, <<"inFlightRequests">>]) of
                true ->
                    IF = max(0, pick_int(Params, [<<"in_flight">>, <<"in_flight_requests">>, <<"inFlightRequests">>], maps:get(in_flight, WState1))),
                    WState1#{in_flight => IF};
                false ->
                    WState1
            end,
            HasCompleted = has_any_key(Params, [<<"latency_ms">>, <<"duration_ms">>, <<"latencyMs">>, <<"durationMs">>, <<"error">>, <<"status">>, <<"requests">>]),
            case HasCompleted of
                true ->
                    ReqCount = max(1, pick_int(Params, [<<"requests">>], 1)),
                    record_completed_request(WState2, Params, ReqCount, NowMs);
                false ->
                    WState2
            end
    end.

record_completed_request(WState, Params, ReqCount, NowMs) ->
    Total = maps:get(total_requests, WState) + ReqCount,
    IsErr = case maps:get(<<"error">>, Params, false) of
        true -> true;
        <<"true">> -> true;
        _ ->
            Status = pick_int(Params, [<<"status">>, <<"status_code">>], 200),
            Status >= 500
    end,
    ErrDelta = case has_any_key(Params, [<<"errors">>, <<"error_count">>]) of
        true -> max(0, pick_int(Params, [<<"errors">>, <<"error_count">>], 0));
        false -> case IsErr of true -> ReqCount; false -> 0 end
    end,
    Errors = maps:get(error_count, WState) + ErrDelta,
    {Latencies1, LatSample} = case pick_opt_num(Params, [<<"latency_ms">>, <<"duration_ms">>, <<"latencyMs">>, <<"durationMs">>]) of
        undefined ->
            {maps:get(latencies, WState), undefined};
        LatVal ->
            F = float(max(0, LatVal)),
            {append_latency(F, maps:get(latencies, WState)), F}
    end,
    Series1 = update_series_bucket(
        maps:get(series, WState),
        NowMs,
        ReqCount,
        ErrDelta,
        LatSample,
        maps:get(active_isolates, WState),
        maps:get(in_flight, WState)
    ),
    WState#{
        total_requests => Total,
        error_count => Errors,
        latencies => Latencies1,
        series => Series1,
        override_percentiles => undefined
    }.

apply_metrics_report(WState0, Params, NowMs) ->
    WState1 = case has_any_key(Params, [<<"in_flight">>, <<"in_flight_requests">>, <<"inFlightRequests">>]) of
        true ->
            IF = max(0, pick_int(Params, [<<"in_flight">>, <<"in_flight_requests">>, <<"inFlightRequests">>], maps:get(in_flight, WState0))),
            WState0#{in_flight => IF};
        false ->
            WState0
    end,
    WState2 = case has_any_key(Params, [<<"active_isolates">>, <<"activeIsolates">>]) of
        true ->
            AI = max(0, pick_int(Params, [<<"active_isolates">>, <<"activeIsolates">>], maps:get(active_isolates, WState1))),
            WState1#{active_isolates => AI};
        false ->
            WState1
    end,
    WState3 = case has_any_key(Params, [<<"total_requests">>, <<"requests">>]) of
        true ->
            TR = max(0, pick_int(Params, [<<"total_requests">>, <<"requests">>], maps:get(total_requests, WState2))),
            WState2#{total_requests => TR};
        false ->
            WState2
    end,
    WState4 = case has_any_key(Params, [<<"error_count">>, <<"errors">>]) of
        true ->
            EC = max(0, pick_int(Params, [<<"error_count">>, <<"errors">>], maps:get(error_count, WState3))),
            WState3#{error_count => EC};
        false ->
            WState3
    end,
    WState5 = case maps:get(<<"latencies_ms">>, Params, maps:get(<<"latencies">>, Params, undefined)) of
        L when is_list(L), L =/= [] ->
            NewLats = lists:foldl(
                fun(V, Acc) when is_number(V) -> append_latency(float(max(0, V)), Acc);
                   (_, Acc) -> Acc
                end,
                maps:get(latencies, WState4),
                L
            ),
            WState4#{latencies => NewLats, override_percentiles => undefined};
        _ ->
            case pick_opt_num(Params, [<<"latency_ms">>, <<"duration_ms">>]) of
                undefined -> WState4;
                LatVal ->
                    WState4#{
                        latencies => append_latency(float(max(0, LatVal)), maps:get(latencies, WState4)),
                        override_percentiles => undefined
                    }
            end
    end,
    WState6 = case {pick_opt_num(Params, [<<"p50_ms">>, <<"p50Ms">>]),
                    pick_opt_num(Params, [<<"p95_ms">>, <<"p95Ms">>]),
                    pick_opt_num(Params, [<<"p99_ms">>, <<"p99Ms">>])} of
        {P50, P95, P99} when P50 =/= undefined; P95 =/= undefined; P99 =/= undefined ->
            WState5#{override_percentiles => {
                round_2dp(default_zero(P50)),
                round_2dp(default_zero(P95)),
                round_2dp(default_zero(P99))
            }};
        _ ->
            WState5
    end,
    Series = update_series_bucket(
        maps:get(series, WState6),
        NowMs,
        0,
        0,
        undefined,
        maps:get(active_isolates, WState6),
        maps:get(in_flight, WState6)
    ),
    WState6#{series => Series}.

evaluate_scaling(WState, Policy, NowMs, SyncActive) ->
    Min = maps:get(<<"min_isolates">>, Policy, 1),
    Max = maps:get(<<"max_isolates">>, Policy, 10),
    MaxReq = max(1, maps:get(<<"max_requests_per_isolate">>, Policy, 100)),
    Threshold = clamp(maps:get(<<"scale_up_threshold_pct">>, Policy, 75), 10, 100),
    CooldownSec = max(0, maps:get(<<"scale_down_cooldown_seconds">>, Policy, 60)),
    TargetConc = max(0, maps:get(<<"target_concurrency">>, Policy, 0)),
    EffectiveMax = case TargetConc > 0 of
        true -> TargetConc;
        false -> max(1, (MaxReq * Threshold) div 100)
    end,

    Active = maps:get(active_isolates, WState),
    InFlight = maps:get(in_flight, WState),
    LastScaleMs = maps:get(last_scale_time_ms, WState),
    UtilPct = compute_utilization(InFlight, Active, Policy),

    RawNeeded = case InFlight of
        0 -> 0;
        _ -> ceil_div(InFlight, EffectiveMax)
    end,
    ClampedTarget = clamp(RawNeeded, Min, Max),

    Decision =
        if
            %% 1. Scale-from-zero immediate wake-up
            Active =:= 0 andalso InFlight > 0 ->
                NewIso = clamp(max(1, RawNeeded), max(1, Min), Max),
                Reason = iolist_to_binary(io_lib:format(
                    "scale-from-zero wake-up: in_flight=~p", [InFlight])),
                {scale, NewIso, Reason};

            %% 2. Immediate scale-up when utilization crosses scaleUpThresholdPct
            UtilPct >= Threshold andalso Active < Max ->
                NewIso = clamp(max(Active + 1, RawNeeded), max(1, Min), Max),
                Reason = iolist_to_binary(io_lib:format(
                    "utilization ~.1f% >= scaleUpThresholdPct ~p%", [float(UtilPct), Threshold])),
                {scale, NewIso, Reason};

            %% 3. Immediate scale-up if policy min_isolates > active or raw target > active
            ClampedTarget > Active ->
                Reason = case Active < Min of
                    true ->
                        iolist_to_binary(io_lib:format("min_isolates floor (~p -> ~p)", [Active, ClampedTarget]));
                    false ->
                        iolist_to_binary(io_lib:format("concurrency target (~p in_flight -> ~p isolates)", [InFlight, ClampedTarget]))
                end,
                {scale, ClampedTarget, Reason};

            %% 4. Immediate clamp if policy max_isolates lowered below active
            Active > Max ->
                Reason = iolist_to_binary(io_lib:format("max_isolates ceiling (~p -> ~p)", [Active, Max])),
                {scale, Max, Reason};

            %% 5. Cooldown-protected scale-down
            ClampedTarget < Active ->
                ElapsedMs = NowMs - LastScaleMs,
                CooldownMs = CooldownSec * 1000,
                case LastScaleMs =:= 0 orelse ElapsedMs >= CooldownMs of
                    true ->
                        Reason = iolist_to_binary(io_lib:format(
                            "scale-down after cooldown (~.1f% utilization, in_flight=~p)", [float(UtilPct), InFlight])),
                        {scale, ClampedTarget, Reason};
                    false ->
                        {hold, Active}
                end;

            %% 6. Steady state
            true ->
                {hold, Active}
        end,

    case Decision of
        {scale, TargetIso, ScaleReason} when TargetIso =/= Active ->
            Event = make_scale_event(NowMs, Active, TargetIso, ScaleReason, InFlight, UtilPct),
            Events = append_bounded_event(Event, maps:get(scale_events, WState)),
            NewActive = case SyncActive of
                true -> TargetIso;
                false -> Active
            end,
            WState#{
                active_isolates => NewActive,
                desired_isolates => TargetIso,
                last_scale_time_ms => NowMs,
                scale_events => Events
            };
        {_, HoldIso} ->
            WState#{desired_isolates => HoldIso}
    end.

%%%===================================================================
%%% Formatting Responses
%%%===================================================================

format_status(Worker, Policy, WState) ->
    Active = maps:get(active_isolates, WState),
    Desired = maps:get(desired_isolates, WState),
    InFlight = maps:get(in_flight, WState),
    Total = maps:get(total_requests, WState),
    Errors = maps:get(error_count, WState),
    {P50, P95, P99} = effective_percentiles(WState),
    UtilPct = compute_utilization(InFlight, Active, Policy),
    LastScaleMs = maps:get(last_scale_time_ms, WState),
    #{
        <<"worker">> => Worker,
        <<"worker_name">> => Worker,
        <<"policy">> => Policy,
        <<"active_isolates">> => Active,
        <<"desired_isolates">> => Desired,
        <<"in_flight">> => InFlight,
        <<"in_flight_requests">> => InFlight,
        <<"total_requests">> => Total,
        <<"error_count">> => Errors,
        <<"p50_ms">> => P50,
        <<"p95_ms">> => P95,
        <<"p99_ms">> => P99,
        <<"utilization_pct">> => UtilPct,
        <<"max_requests_per_isolate">> => maps:get(<<"max_requests_per_isolate">>, Policy, 100),
        <<"last_scale_time_ms">> => LastScaleMs,
        <<"last_scale_time">> => workerd_rpc_config:iso8601_from_ms(LastScaleMs),
        <<"scale_events">> => maps:get(scale_events, WState)
    }.

format_metrics(Worker, Policy, WState) ->
    Status = format_status(Worker, Policy, WState),
    Total = maps:get(<<"total_requests">>, Status),
    Errors = maps:get(<<"error_count">>, Status),
    ErrRate = case Total of
        0 -> 0.0;
        _ -> round_2dp((Errors * 100.0) / Total)
    end,
    Series = [format_series_bucket(B) || B <- lists:reverse(maps:get(series, WState))],
    Status#{
        <<"requests">> => Total,
        <<"errors">> => Errors,
        <<"error_rate_pct">> => ErrRate,
        <<"series">> => Series
    }.

effective_percentiles(#{override_percentiles := {P50, P95, P99}}) ->
    {P50, P95, P99};
effective_percentiles(#{latencies := Lats}) ->
    percentiles(Lats).

%%%===================================================================
%%% Internal Helpers
%%%===================================================================

compute_utilization(0, _Active, _Policy) ->
    0.0;
compute_utilization(InFlight, Active, Policy) ->
    MaxReq = max(1, maps:get(<<"max_requests_per_isolate">>, Policy, 100)),
    Capacity = max(1, Active) * MaxReq,
    round_1dp((InFlight * 100.0) / Capacity).

make_scale_event(NowMs, FromIso, ToIso, Reason, InFlight, UtilPct) ->
    #{
        <<"timestamp">> => workerd_rpc_config:iso8601_from_ms(NowMs),
        <<"timestamp_ms">> => NowMs,
        <<"from_isolates">> => FromIso,
        <<"to_isolates">> => ToIso,
        <<"reason">> => Reason,
        <<"in_flight_requests">> => InFlight,
        <<"utilization_pct">> => round_1dp(float(UtilPct))
    }.

append_bounded_event(Event, Events) ->
    lists:sublist([Event | Events], ?MAX_SCALE_EVENTS).

append_latency(Val, Lats) ->
    lists:sublist([Val | Lats], ?MAX_LATENCY_SAMPLES).

update_series_bucket(Buckets, NowMs, ReqDelta, ErrDelta, LatOpt, Active, InFlight) ->
    MinuteKey = NowMs div 60000,
    case Buckets of
        [#{minute := MinuteKey} = Cur | Rest] ->
            Lats1 = case LatOpt of
                undefined -> maps:get(latencies, Cur);
                L -> append_latency(L, maps:get(latencies, Cur))
            end,
            Updated = Cur#{
                requests => maps:get(requests, Cur) + ReqDelta,
                errors => maps:get(errors, Cur) + ErrDelta,
                latencies => Lats1,
                active_isolates => Active,
                in_flight => InFlight
            },
            [Updated | Rest];
        _ ->
            Lats0 = case LatOpt of
                undefined -> [];
                L -> [L]
            end,
            NewBucket = #{
                minute => MinuteKey,
                timestamp_ms => MinuteKey * 60000,
                requests => ReqDelta,
                errors => ErrDelta,
                latencies => Lats0,
                active_isolates => Active,
                in_flight => InFlight
            },
            lists:sublist([NewBucket | Buckets], ?MAX_SERIES_BUCKETS)
    end.

format_series_bucket(B) ->
    {P50, P95, P99} = percentiles(maps:get(latencies, B, [])),
    #{
        <<"timestamp">> => workerd_rpc_config:iso8601_from_ms(maps:get(timestamp_ms, B, 0)),
        <<"requests">> => maps:get(requests, B, 0),
        <<"errors">> => maps:get(errors, B, 0),
        <<"p50_ms">> => P50,
        <<"p95_ms">> => P95,
        <<"p99_ms">> => P99,
        <<"active_isolates">> => maps:get(active_isolates, B, 0),
        <<"in_flight_requests">> => maps:get(in_flight, B, 0)
    }.

nth_percentile(Sorted, N, P) ->
    Idx = clamp(ceil(P * N), 1, N),
    float(lists:nth(Idx, Sorted)).

ceil_div(Num, Den) when Num > 0, Den > 0 ->
    (Num + Den - 1) div Den;
ceil_div(_, _) ->
    0.

clamp(Val, Min, _Max) when Val < Min -> Min;
clamp(Val, _Min, Max) when Val > Max -> Max;
clamp(Val, _Min, _Max) -> Val.

round_1dp(Val) ->
    round(Val * 10.0) / 10.0.

round_2dp(Val) ->
    round(Val * 100.0) / 100.0.

default_zero(undefined) -> 0.0;
default_zero(N) -> float(N).

get_now_ms(Params) ->
    case pick_int(Params, [<<"now_ms">>, <<"timestamp_ms">>], 0) of
        Ms when Ms > 0 -> Ms;
        _ -> erlang:system_time(millisecond)
    end.

norm_worker(W) ->
    string:trim(workerd_rpc_config:to_binary(W)).

has_any_key(_Map, []) -> false;
has_any_key(Map, [K | Rest]) ->
    case maps:is_key(K, Map) of
        true -> true;
        false -> has_any_key(Map, Rest)
    end.

pick_int(_Map, [], Default) -> Default;
pick_int(Map, [K | Rest], Default) ->
    case maps:find(K, Map) of
        {ok, V} when V =/= undefined, V =/= null ->
            workerd_rpc_config:to_integer(V, Default);
        _ ->
            pick_int(Map, Rest, Default)
    end.

pick_num(Map, Keys, Default) ->
    case pick_opt_num(Map, Keys) of
        undefined -> Default;
        N -> N
    end.

pick_opt_num(_Map, []) -> undefined;
pick_opt_num(Map, [K | Rest]) ->
    case maps:find(K, Map) of
        {ok, V} when is_number(V) -> V;
        {ok, V} when is_binary(V) -> parse_num_bin(V, fun() -> pick_opt_num(Map, Rest) end);
        {ok, V} when is_list(V) -> parse_num_bin(list_to_binary(V), fun() -> pick_opt_num(Map, Rest) end);
        _ -> pick_opt_num(Map, Rest)
    end.

parse_num_bin(Bin, Fallback) ->
    Trimmed = string:trim(Bin),
    try binary_to_float(Trimmed)
    catch _:_ ->
        try float(binary_to_integer(Trimmed))
        catch _:_ -> Fallback()
        end
    end.
