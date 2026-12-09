-module(workerd_binding_workflows).
-behaviour(workerd_native_binding).

-export([
    info/0,
    init/1,
    handle_rpc/3,
    stats/0,
    %% Helpers exported for testing/introspection
    parse_duration_ms/1,
    reset_state/0
]).

-define(DEFS_TAB, workerd_workflows_defs).
-define(INSTANCES_TAB, workerd_workflows_instances).
-define(STEPS_TAB, workerd_workflows_steps).
-define(EVENTS_TAB, workerd_workflows_events).
-define(SEQ_TAB, workerd_workflows_seq).

-define(MAX_BATCH_SIZE, 100).
-define(MAX_ID_LEN, 100).
-define(HTTP_TIMEOUT_MS, 15000).

%%%===================================================================
%%% workerd_native_binding callbacks
%%%===================================================================

info() ->
    Provider = active_provider(#{}),
    #{
        key => <<"workflows">>,
        name => <<"Workflows">>,
        wrangler_types => [<<"workflow">>],
        category => <<"Orchestration">>,
        description => <<"Durable multi-step execution state machines with memoized steps, sleeps, and events">>,
        toml_block => <<"[[workflows]]">>,
        docs_url => <<"https://developers.cloudflare.com/workflows/build/workers-api/">>,
        default_enabled => true,
        backend => backend_label(Provider),
        requires_downstream => false,
        downstream_configured => true,
        downstream_provider => Provider,
        downstream_hint => <<"Optional: configure BINDING_WORKFLOWS_PROVIDER=temporal and BINDING_WORKFLOWS_ENDPOINT to delegate to an external Temporal/HTTP workflow engine; defaults to native Erlang/OTP durable ETS engine.">>,
        methods => [
            <<"create">>,
            <<"create_batch">>,
            <<"get">>,
            <<"status">>,
            <<"pause">>,
            <<"resume">>,
            <<"terminate">>,
            <<"restart">>,
            <<"send_event">>,
            <<"step_get">>,
            <<"step_put">>,
            <<"step_sleep">>,
            <<"step_wait_for_event">>,
            <<"complete">>,
            <<"fail">>,
            <<"list_instances">>,
            <<"list_workflows">>
        ]
    }.

init(_Config) ->
    ensure_tables(),
    ok.

stats() ->
    ensure_tables(),
    InstanceCount = ets_size(?INSTANCES_TAB),
    WorkflowCount = ets_size(?DEFS_TAB),
    StepCount = ets_size(?STEPS_TAB),
    Provider = active_provider(#{}),
    #{
        <<"resource_count">> => InstanceCount,
        <<"workflow_count">> => WorkflowCount,
        <<"instance_count">> => InstanceCount,
        <<"step_count">> => StepCount,
        <<"requires_downstream">> => false,
        <<"downstream_configured">> => true,
        <<"downstream_provider">> => Provider,
        <<"downstream_hint">> => <<"Optional: set BINDING_WORKFLOWS_ENDPOINT to use an external Temporal/HTTP workflow engine.">>
    }.

handle_rpc(Op, Payload0, Meta0) ->
    ensure_tables(),
    OpBin = workerd_rpc_config:to_binary(Op),
    Payload = workerd_rpc_config:ensure_map(Payload0),
    Meta = workerd_rpc_config:ensure_map(Meta0),
    case resolve_external_endpoint(Meta) of
        {ok, Endpoint, Provider, Token} ->
            forward_to_external(Endpoint, Provider, Token, OpBin, Payload, Meta);
        none ->
            dispatch_native(OpBin, Payload, Meta)
    end.

%%%===================================================================
%%% Native Erlang/OTP Durable Workflow State Engine
%%%===================================================================

dispatch_native(<<"create">>, Payload, Meta) ->
    op_create(Payload, Meta);
dispatch_native(<<"create_batch">>, Payload, Meta) ->
    op_create_batch(Payload, Meta);
dispatch_native(<<"get">>, Payload, Meta) ->
    op_get(Payload, Meta);
dispatch_native(<<"status">>, Payload, Meta) ->
    op_status(Payload, Meta);
dispatch_native(<<"pause">>, Payload, Meta) ->
    op_pause(Payload, Meta);
dispatch_native(<<"resume">>, Payload, Meta) ->
    op_resume(Payload, Meta);
dispatch_native(<<"terminate">>, Payload, Meta) ->
    op_terminate(Payload, Meta);
dispatch_native(<<"restart">>, Payload, Meta) ->
    op_restart(Payload, Meta);
dispatch_native(<<"send_event">>, Payload, Meta) ->
    op_send_event(Payload, Meta);
dispatch_native(<<"step_get">>, Payload, Meta) ->
    op_step_get(Payload, Meta);
dispatch_native(<<"step_put">>, Payload, Meta) ->
    op_step_put(Payload, Meta);
dispatch_native(<<"step_sleep">>, Payload, Meta) ->
    op_step_sleep(Payload, Meta);
dispatch_native(<<"step_wait_for_event">>, Payload, Meta) ->
    op_step_wait_for_event(Payload, Meta);
dispatch_native(<<"complete">>, Payload, Meta) ->
    op_complete(Payload, Meta);
dispatch_native(<<"fail">>, Payload, Meta) ->
    op_fail(Payload, Meta);
dispatch_native(<<"list_instances">>, Payload, Meta) ->
    op_list_instances(Payload, Meta);
dispatch_native(<<"list_workflows">>, _Payload, _Meta) ->
    op_list_workflows();
dispatch_native(Op, _Payload, _Meta) ->
    {error, <<"unsupported_op">>, <<"Unsupported workflows operation: ", Op/binary>>}.

%% --- create ---

op_create(Payload, Meta) ->
    WfName = extract_workflow_name(Payload, Meta),
    RawId = pick_bin(Payload, [<<"id">>, <<"instance_id">>, <<"instanceId">>], <<>>),
    InstanceId = case RawId of
        <<>> -> generate_uuid();
        _ -> RawId
    end,
    case validate_instance_id(InstanceId) of
        ok ->
            Key = {WfName, InstanceId},
            case ets:lookup(?INSTANCES_TAB, Key) of
                [{_, _Existing}] ->
                    {error, <<"instance_already_exists">>,
                     <<"Workflow instance '", InstanceId/binary, "' already exists in workflow '", WfName/binary, "'">>};
                [] ->
                    Instance = build_new_instance(WfName, InstanceId, Payload, Meta),
                    upsert_workflow_def(WfName, Instance),
                    ets:insert(?INSTANCES_TAB, {Key, Instance}),
                    ets:insert(?EVENTS_TAB, {Key, []}),
                    ets:insert(?SEQ_TAB, {Key, 0}),
                    maybe_dispatch_instance(Instance, Payload),
                    Current = read_instance_or(Key, Instance),
                    {ok, format_instance_summary(Current)}
            end;
        {error, Code, Msg} ->
            {error, Code, Msg}
    end.

%% --- create_batch ---

op_create_batch(Payload, Meta) ->
    WfName = extract_workflow_name(Payload, Meta),
    Items = case pick_val(Payload, [<<"batch">>, <<"items">>, <<"instances">>], undefined) of
        L when is_list(L) -> L;
        _ -> invalid
    end,
    case Items of
        invalid ->
            {error, <<"invalid_batch">>, <<"Expected 'batch' array of workflow creation options">>};
        [] ->
            {ok, #{<<"workflow">> => WfName, <<"instances">> => [], <<"count">> => 0}};
        List when length(List) > ?MAX_BATCH_SIZE ->
            {error, <<"batch_too_large">>,
             <<"createBatch supports at most 100 workflow instances per call">>};
        List ->
            prepare_and_insert_batch(WfName, List, Payload, Meta)
    end.

prepare_and_insert_batch(WfName, List, ParentPayload, Meta) ->
    Prepared = prepare_batch_items(WfName, List, ParentPayload, Meta, #{}, []),
    case Prepared of
        {error, Code, Msg} ->
            {error, Code, Msg};
        {ok, Instances} ->
            Summaries = lists:map(
                fun(Inst) ->
                    Key = {WfName, maps:get(<<"id">>, Inst)},
                    upsert_workflow_def(WfName, Inst),
                    ets:insert(?INSTANCES_TAB, {Key, Inst}),
                    ets:insert(?EVENTS_TAB, {Key, []}),
                    ets:insert(?SEQ_TAB, {Key, 0}),
                    maybe_dispatch_instance(Inst, ParentPayload),
                    Current = read_instance_or(Key, Inst),
                    format_instance_summary(Current)
                end,
                Instances
            ),
            {ok, #{
                <<"workflow">> => WfName,
                <<"instances">> => Summaries,
                <<"count">> => length(Summaries)
            }}
    end.

prepare_batch_items(_WfName, [], _Parent, _Meta, _Seen, Acc) ->
    {ok, lists:reverse(Acc)};
prepare_batch_items(WfName, [Item0 | Rest], Parent, Meta, Seen, Acc) ->
    Item = workerd_rpc_config:ensure_map(Item0),
    Merged = maps:merge(
        maps:with([<<"class_name">>, <<"className">>, <<"script_name">>, <<"scriptName">>,
                   <<"namespace">>, <<"target_url">>, <<"targetUrl">>, <<"dispatch">>], Parent),
        Item
    ),
    RawId = pick_bin(Item, [<<"id">>, <<"instance_id">>, <<"instanceId">>], <<>>),
    Id = case RawId of
        <<>> -> generate_uuid();
        _ -> RawId
    end,
    case validate_instance_id(Id) of
        {error, Code, Msg} ->
            {error, Code, Msg};
        ok ->
            case maps:is_key(Id, Seen) of
                true ->
                    {error, <<"duplicate_instance_id">>,
                     <<"Duplicate instance ID '", Id/binary, "' in createBatch">>};
                false ->
                    case ets:lookup(?INSTANCES_TAB, {WfName, Id}) of
                        [{_, _}] ->
                            {error, <<"instance_already_exists">>,
                             <<"Workflow instance '", Id/binary, "' already exists">>};
                        [] ->
                            Inst = build_new_instance(WfName, Id, Merged, Meta),
                            prepare_batch_items(WfName, Rest, Parent, Meta, Seen#{Id => true}, [Inst | Acc])
                    end
            end
    end.

%% --- get ---

op_get(Payload, Meta) ->
    case lookup_instance(Payload, Meta) of
        {ok, Key, Inst0} ->
            Inst = maybe_advance_sleep(Key, Inst0),
            {ok, format_instance_detail(Key, Inst)};
        {error, Code, Msg} ->
            {error, Code, Msg}
    end.

%% --- status ---

op_status(Payload, Meta) ->
    case lookup_instance(Payload, Meta) of
        {ok, Key, Inst0} ->
            Inst = maybe_advance_sleep(Key, Inst0),
            {ok, format_instance_status(Key, Inst)};
        {error, Code, Msg} ->
            {error, Code, Msg}
    end.

%% --- pause ---

op_pause(Payload, Meta) ->
    case lookup_instance(Payload, Meta) of
        {ok, Key, Inst} ->
            Status = maps:get(<<"status">>, Inst),
            case Status of
                <<"paused">> ->
                    {ok, format_instance_status(Key, Inst)};
                S when S =:= <<"complete">>; S =:= <<"terminated">>; S =:= <<"errored">> ->
                    {error, <<"invalid_state">>,
                     <<"Cannot pause workflow instance in state '", S/binary, "'">>};
                _ ->
                    NowMs = now_ms(),
                    IsoNow = workerd_rpc_config:iso8601_from_ms(NowMs),
                    Updated = Inst#{
                        <<"status">> => <<"paused">>,
                        <<"paused_at">> => IsoNow,
                        <<"updated_at">> => IsoNow,
                        <<"updated_at_ms">> => NowMs
                    },
                    ets:insert(?INSTANCES_TAB, {Key, Updated}),
                    {ok, format_instance_status(Key, Updated)}
            end;
        {error, Code, Msg} ->
            {error, Code, Msg}
    end.

%% --- resume ---

op_resume(Payload, Meta) ->
    case lookup_instance(Payload, Meta) of
        {ok, Key, Inst} ->
            Status = maps:get(<<"status">>, Inst),
            case Status of
                <<"running">> ->
                    {ok, format_instance_status(Key, Inst)};
                S when S =:= <<"complete">>; S =:= <<"terminated">>; S =:= <<"errored">> ->
                    {error, <<"invalid_state">>,
                     <<"Cannot resume workflow instance in state '", S/binary, "'">>};
                _ ->
                    NowMs = now_ms(),
                    IsoNow = workerd_rpc_config:iso8601_from_ms(NowMs),
                    StartedAt = case maps:get(<<"started_at">>, Inst, null) of
                        null -> IsoNow;
                        Existing -> Existing
                    end,
                    Updated = Inst#{
                        <<"status">> => <<"running">>,
                        <<"started_at">> => StartedAt,
                        <<"paused_at">> => null,
                        <<"updated_at">> => IsoNow,
                        <<"updated_at_ms">> => NowMs
                    },
                    ets:insert(?INSTANCES_TAB, {Key, Updated}),
                    maybe_dispatch_instance(Updated, Payload),
                    Current = read_instance_or(Key, Updated),
                    {ok, format_instance_status(Key, Current)}
            end;
        {error, Code, Msg} ->
            {error, Code, Msg}
    end.

%% --- terminate ---

op_terminate(Payload, Meta) ->
    case lookup_instance(Payload, Meta) of
        {ok, Key, Inst} ->
            Status = maps:get(<<"status">>, Inst),
            case Status of
                <<"terminated">> ->
                    {ok, format_instance_status(Key, Inst)};
                <<"complete">> ->
                    {error, <<"invalid_state">>,
                     <<"Cannot terminate workflow instance that is already complete">>};
                _ ->
                    NowMs = now_ms(),
                    IsoNow = workerd_rpc_config:iso8601_from_ms(NowMs),
                    Updated = Inst#{
                        <<"status">> => <<"terminated">>,
                        <<"terminated_at">> => IsoNow,
                        <<"sleep_until_ms">> => null,
                        <<"waiting_event_type">> => null,
                        <<"updated_at">> => IsoNow,
                        <<"updated_at_ms">> => NowMs
                    },
                    ets:insert(?INSTANCES_TAB, {Key, Updated}),
                    {ok, format_instance_status(Key, Updated)}
            end;
        {error, Code, Msg} ->
            {error, Code, Msg}
    end.

%% --- restart ---

op_restart(Payload, Meta) ->
    case lookup_instance(Payload, Meta) of
        {ok, Key, Inst} ->
            NowMs = now_ms(),
            IsoNow = workerd_rpc_config:iso8601_from_ms(NowMs),
            delete_instance_steps(Key),
            ets:insert(?EVENTS_TAB, {Key, []}),
            ets:insert(?SEQ_TAB, {Key, 0}),
            RunCount = maps:get(<<"run_count">>, Inst, 1) + 1,
            Updated = Inst#{
                <<"status">> => <<"queued">>,
                <<"output">> => null,
                <<"error">> => null,
                <<"started_at">> => null,
                <<"completed_at">> => null,
                <<"paused_at">> => null,
                <<"terminated_at">> => null,
                <<"sleep_until_ms">> => null,
                <<"waiting_event_type">> => null,
                <<"waiting_step">> => null,
                <<"run_count">> => RunCount,
                <<"updated_at">> => IsoNow,
                <<"updated_at_ms">> => NowMs
            },
            ets:insert(?INSTANCES_TAB, {Key, Updated}),
            maybe_dispatch_instance(Updated, Payload),
            Current = read_instance_or(Key, Updated),
            {ok, format_instance_status(Key, Current)};
        {error, Code, Msg} ->
            {error, Code, Msg}
    end.

%% --- send_event ---

op_send_event(Payload, Meta) ->
    EventType = pick_bin(Payload, [<<"type">>, <<"event_type">>, <<"eventType">>], <<>>),
    case EventType of
        <<>> ->
            {error, <<"invalid_event">>, <<"sendEvent requires a non-empty 'type'">>};
        _ ->
            case lookup_instance(Payload, Meta) of
                {ok, Key, Inst} ->
                    Status = maps:get(<<"status">>, Inst),
                    case Status of
                        S when S =:= <<"complete">>; S =:= <<"terminated">> ->
                            {error, <<"invalid_state">>,
                             <<"Cannot send event to workflow instance in state '", S/binary, "'">>};
                        _ ->
                            NowMs = now_ms(),
                            IsoNow = workerd_rpc_config:iso8601_from_ms(NowMs),
                            EventPayload = maps:get(<<"payload">>, Payload, null),
                            Event = #{
                                <<"id">> => generate_uuid(),
                                <<"type">> => EventType,
                                <<"payload">> => EventPayload,
                                <<"timestamp">> => IsoNow,
                                <<"timestamp_ms">> => NowMs
                            },
                            WaitingType = maps:get(<<"waiting_event_type">>, Inst, null),
                            WaitingStep = maps:get(<<"waiting_step">>, Inst, null),
                            case Status =:= <<"waiting">> andalso WaitingType =:= EventType of
                                true ->
                                    %% Immediately fulfill waiting step and resume instance!
                                    fulfill_waiting_event_step(Key, WaitingStep, EventType, Event, NowMs, IsoNow),
                                    Updated = Inst#{
                                        <<"status">> => <<"running">>,
                                        <<"waiting_event_type">> => null,
                                        <<"waiting_step">> => null,
                                        <<"updated_at">> => IsoNow,
                                        <<"updated_at_ms">> => NowMs
                                    },
                                    ets:insert(?INSTANCES_TAB, {Key, Updated}),
                                    maybe_dispatch_instance(Updated, Payload),
                                    Current = read_instance_or(Key, Updated),
                                    {ok, #{
                                        <<"ok">> => true,
                                        <<"delivered">> => true,
                                        <<"woke_instance">> => true,
                                        <<"event">> => Event,
                                        <<"status">> => maps:get(<<"status">>, Current)
                                    }};
                                false ->
                                    ExistingEvents = get_events(Key),
                                    ets:insert(?EVENTS_TAB, {Key, ExistingEvents ++ [Event]}),
                                    Updated = Inst#{
                                        <<"updated_at">> => IsoNow,
                                        <<"updated_at_ms">> => NowMs
                                    },
                                    ets:insert(?INSTANCES_TAB, {Key, Updated}),
                                    {ok, #{
                                        <<"ok">> => true,
                                        <<"delivered">> => true,
                                        <<"woke_instance">> => false,
                                        <<"event">> => Event,
                                        <<"status">> => Status
                                    }}
                            end
                    end;
                {error, Code, Msg} ->
                    {error, Code, Msg}
            end
    end.

%% --- step_get ---

op_step_get(Payload, Meta) ->
    StepName = pick_bin(Payload, [<<"step">>, <<"name">>, <<"step_name">>, <<"stepName">>], <<>>),
    case StepName of
        <<>> ->
            {error, <<"invalid_step">>, <<"step_get requires 'step' name">>};
        _ ->
            case lookup_instance(Payload, Meta) of
                {ok, {WfName, Id} = Key, Inst0} ->
                    _ = maybe_advance_sleep(Key, Inst0),
                    case ets:lookup(?STEPS_TAB, {WfName, Id, StepName}) of
                        [{_, Step}] ->
                            {ok, #{<<"found">> => true, <<"step">> => Step}};
                        [] ->
                            {ok, #{<<"found">> => false, <<"step">> => null}}
                    end;
                {error, Code, Msg} ->
                    {error, Code, Msg}
            end
    end.

%% --- step_put ---

op_step_put(Payload, Meta) ->
    StepName = pick_bin(Payload, [<<"step">>, <<"name">>, <<"step_name">>, <<"stepName">>], <<>>),
    case StepName of
        <<>> ->
            {error, <<"invalid_step">>, <<"step_put requires 'step' name">>};
        _ ->
            case lookup_instance(Payload, Meta) of
                {ok, {WfName, Id} = Key, Inst} ->
                    case maps:get(<<"status">>, Inst) of
                        <<"terminated">> ->
                            {error, <<"invalid_state">>, <<"Workflow instance is terminated">>};
                        <<"paused">> ->
                            {error, <<"instance_paused">>, <<"Workflow instance is paused">>};
                        CurStatus ->
                            NowMs = now_ms(),
                            IsoNow = workerd_rpc_config:iso8601_from_ms(NowMs),
                            Kind = pick_bin(Payload, [<<"kind">>], <<"do">>),
                            StepStatus = pick_bin(Payload, [<<"status">>], <<"completed">>),
                            Result = maps:get(<<"result">>, Payload, maps:get(<<"output">>, Payload, null)),
                            Err = maps:get(<<"error">>, Payload, null),
                            Attempts = workerd_rpc_config:to_integer(maps:get(<<"attempts">>, Payload, 1), 1),
                            Seq = step_seq_for(Key, StepName),
                            Step = #{
                                <<"name">> => StepName,
                                <<"kind">> => Kind,
                                <<"status">> => StepStatus,
                                <<"result">> => Result,
                                <<"error">> => Err,
                                <<"attempts">> => Attempts,
                                <<"seq">> => Seq,
                                <<"wake_at_ms">> => null,
                                <<"event_type">> => null,
                                <<"updated_at">> => IsoNow,
                                <<"updated_at_ms">> => NowMs
                            },
                            ets:insert(?STEPS_TAB, {{WfName, Id, StepName}, Step}),
                            NewInstStatus = case CurStatus of
                                <<"queued">> -> <<"running">>;
                                Other -> Other
                            end,
                            StartedAt = case maps:get(<<"started_at">>, Inst, null) of
                                null -> IsoNow;
                                Existing -> Existing
                            end,
                            UpdatedInst = Inst#{
                                <<"status">> => NewInstStatus,
                                <<"started_at">> => StartedAt,
                                <<"updated_at">> => IsoNow,
                                <<"updated_at_ms">> => NowMs
                            },
                            ets:insert(?INSTANCES_TAB, {Key, UpdatedInst}),
                            {ok, #{<<"ok">> => true, <<"step">> => Step}}
                    end;
                {error, Code, Msg} ->
                    {error, Code, Msg}
            end
    end.

%% --- step_sleep ---

op_step_sleep(Payload, Meta) ->
    StepName = pick_bin(Payload, [<<"step">>, <<"name">>, <<"step_name">>, <<"stepName">>], <<>>),
    case StepName of
        <<>> ->
            {error, <<"invalid_step">>, <<"step_sleep requires 'step' name">>};
        _ ->
            case lookup_instance(Payload, Meta) of
                {ok, {WfName, Id} = Key, Inst0} ->
                    Inst = maybe_advance_sleep(Key, Inst0),
                    case maps:get(<<"status">>, Inst) of
                        <<"terminated">> ->
                            {error, <<"invalid_state">>, <<"Workflow instance is terminated">>};
                        <<"paused">> ->
                            {error, <<"instance_paused">>, <<"Workflow instance is paused">>};
                        _ ->
                            NowMs = now_ms(),
                            IsoNow = workerd_rpc_config:iso8601_from_ms(NowMs),
                            case ets:lookup(?STEPS_TAB, {WfName, Id, StepName}) of
                                [{_, #{<<"status">> := <<"completed">>} = Cached}] ->
                                    {ok, #{
                                        <<"completed">> => true,
                                        <<"cached">> => true,
                                        <<"sleep_ms">> => 0,
                                        <<"wake_at_ms">> => maps:get(<<"wake_at_ms">>, Cached, NowMs),
                                        <<"step">> => Cached
                                    }};
                                [{_, #{<<"status">> := <<"sleeping">>, <<"wake_at_ms">> := ExistingWake} = Sleeping}] ->
                                    if
                                        ExistingWake =< NowMs ->
                                            DoneStep = Sleeping#{
                                                <<"status">> => <<"completed">>,
                                                <<"updated_at">> => IsoNow,
                                                <<"updated_at_ms">> => NowMs
                                            },
                                            ets:insert(?STEPS_TAB, {{WfName, Id, StepName}, DoneStep}),
                                            mark_instance_awake(Key, Inst, NowMs, IsoNow),
                                            {ok, #{
                                                <<"completed">> => true,
                                                <<"cached">> => false,
                                                <<"sleep_ms">> => 0,
                                                <<"wake_at_ms">> => ExistingWake,
                                                <<"step">> => DoneStep
                                            }};
                                        true ->
                                            {ok, #{
                                                <<"completed">> => false,
                                                <<"cached">> => false,
                                                <<"status">> => <<"sleeping">>,
                                                <<"sleep_ms">> => ExistingWake - NowMs,
                                                <<"wake_at_ms">> => ExistingWake,
                                                <<"step">> => Sleeping
                                            }}
                                    end;
                                _ ->
                                    Kind = pick_bin(Payload, [<<"kind">>], <<"sleep">>),
                                    case compute_wake_at_ms(Payload, NowMs) of
                                        {error, Code, Msg} ->
                                            {error, Code, Msg};
                                        {ok, WakeAtMs} ->
                                            Seq = step_seq_for(Key, StepName),
                                            SleepMs = max(0, WakeAtMs - NowMs),
                                            case SleepMs =:= 0 of
                                                true ->
                                                    Step = #{
                                                        <<"name">> => StepName,
                                                        <<"kind">> => Kind,
                                                        <<"status">> => <<"completed">>,
                                                        <<"result">> => null,
                                                        <<"error">> => null,
                                                        <<"attempts">> => 1,
                                                        <<"seq">> => Seq,
                                                        <<"wake_at_ms">> => WakeAtMs,
                                                        <<"event_type">> => null,
                                                        <<"updated_at">> => IsoNow,
                                                        <<"updated_at_ms">> => NowMs
                                                    },
                                                    ets:insert(?STEPS_TAB, {{WfName, Id, StepName}, Step}),
                                                    mark_instance_awake(Key, Inst, NowMs, IsoNow),
                                                    {ok, #{
                                                        <<"completed">> => true,
                                                        <<"cached">> => false,
                                                        <<"sleep_ms">> => 0,
                                                        <<"wake_at_ms">> => WakeAtMs,
                                                        <<"step">> => Step
                                                    }};
                                                false ->
                                                    Step = #{
                                                        <<"name">> => StepName,
                                                        <<"kind">> => Kind,
                                                        <<"status">> => <<"sleeping">>,
                                                        <<"result">> => null,
                                                        <<"error">> => null,
                                                        <<"attempts">> => 1,
                                                        <<"seq">> => Seq,
                                                        <<"wake_at_ms">> => WakeAtMs,
                                                        <<"event_type">> => null,
                                                        <<"updated_at">> => IsoNow,
                                                        <<"updated_at_ms">> => NowMs
                                                    },
                                                    ets:insert(?STEPS_TAB, {{WfName, Id, StepName}, Step}),
                                                    UpdatedInst = Inst#{
                                                        <<"status">> => <<"waiting">>,
                                                        <<"sleep_until_ms">> => WakeAtMs,
                                                        <<"waiting_step">> => StepName,
                                                        <<"updated_at">> => IsoNow,
                                                        <<"updated_at_ms">> => NowMs
                                                    },
                                                    ets:insert(?INSTANCES_TAB, {Key, UpdatedInst}),
                                                    schedule_sleep_wakeup(Key, StepName, WakeAtMs, SleepMs),
                                                    {ok, #{
                                                        <<"completed">> => false,
                                                        <<"cached">> => false,
                                                        <<"status">> => <<"sleeping">>,
                                                        <<"sleep_ms">> => SleepMs,
                                                        <<"wake_at_ms">> => WakeAtMs,
                                                        <<"step">> => Step
                                                    }}
                                            end
                                    end
                            end
                    end;
                {error, Code, Msg} ->
                    {error, Code, Msg}
            end
    end.

%% --- step_wait_for_event ---

op_step_wait_for_event(Payload, Meta) ->
    StepName = pick_bin(Payload, [<<"step">>, <<"name">>, <<"step_name">>, <<"stepName">>], <<>>),
    EventType = pick_bin(Payload, [<<"type">>, <<"event_type">>, <<"eventType">>], <<>>),
    case {StepName, EventType} of
        {<<>>, _} ->
            {error, <<"invalid_step">>, <<"step_wait_for_event requires 'step' name">>};
        {_, <<>>} ->
            {error, <<"invalid_event">>, <<"step_wait_for_event requires event 'type'">>};
        _ ->
            case lookup_instance(Payload, Meta) of
                {ok, {WfName, Id} = Key, Inst} ->
                    case maps:get(<<"status">>, Inst) of
                        <<"terminated">> ->
                            {error, <<"invalid_state">>, <<"Workflow instance is terminated">>};
                        <<"paused">> ->
                            {error, <<"instance_paused">>, <<"Workflow instance is paused">>};
                        _ ->
                            NowMs = now_ms(),
                            IsoNow = workerd_rpc_config:iso8601_from_ms(NowMs),
                            case ets:lookup(?STEPS_TAB, {WfName, Id, StepName}) of
                                [{_, #{<<"status">> := <<"completed">>, <<"result">> := CachedEvent} = CachedStep}] ->
                                    {ok, #{
                                        <<"found">> => true,
                                        <<"cached">> => true,
                                        <<"event">> => CachedEvent,
                                        <<"step">> => CachedStep
                                    }};
                                _ ->
                                    case pop_matching_event(Key, EventType) of
                                        {ok, Event} ->
                                            Seq = step_seq_for(Key, StepName),
                                            Step = #{
                                                <<"name">> => StepName,
                                                <<"kind">> => <<"waitForEvent">>,
                                                <<"status">> => <<"completed">>,
                                                <<"result">> => Event,
                                                <<"error">> => null,
                                                <<"attempts">> => 1,
                                                <<"seq">> => Seq,
                                                <<"wake_at_ms">> => null,
                                                <<"event_type">> => EventType,
                                                <<"updated_at">> => IsoNow,
                                                <<"updated_at_ms">> => NowMs
                                            },
                                            ets:insert(?STEPS_TAB, {{WfName, Id, StepName}, Step}),
                                            mark_instance_awake(Key, Inst, NowMs, IsoNow),
                                            {ok, #{
                                                <<"found">> => true,
                                                <<"cached">> => false,
                                                <<"event">> => Event,
                                                <<"step">> => Step
                                            }};
                                        not_found ->
                                            Seq = step_seq_for(Key, StepName),
                                            Step = #{
                                                <<"name">> => StepName,
                                                <<"kind">> => <<"waitForEvent">>,
                                                <<"status">> => <<"waiting">>,
                                                <<"result">> => null,
                                                <<"error">> => null,
                                                <<"attempts">> => 1,
                                                <<"seq">> => Seq,
                                                <<"wake_at_ms">> => null,
                                                <<"event_type">> => EventType,
                                                <<"updated_at">> => IsoNow,
                                                <<"updated_at_ms">> => NowMs
                                            },
                                            ets:insert(?STEPS_TAB, {{WfName, Id, StepName}, Step}),
                                            UpdatedInst = Inst#{
                                                <<"status">> => <<"waiting">>,
                                                <<"waiting_event_type">> => EventType,
                                                <<"waiting_step">> => StepName,
                                                <<"updated_at">> => IsoNow,
                                                <<"updated_at_ms">> => NowMs
                                            },
                                            ets:insert(?INSTANCES_TAB, {Key, UpdatedInst}),
                                            {ok, #{
                                                <<"found">> => false,
                                                <<"cached">> => false,
                                                <<"status">> => <<"waiting">>,
                                                <<"event_type">> => EventType,
                                                <<"step">> => Step
                                            }}
                                    end
                            end
                    end;
                {error, Code, Msg} ->
                    {error, Code, Msg}
            end
    end.

%% --- complete ---

op_complete(Payload, Meta) ->
    case lookup_instance(Payload, Meta) of
        {ok, Key, Inst} ->
            NowMs = now_ms(),
            IsoNow = workerd_rpc_config:iso8601_from_ms(NowMs),
            Output = maps:get(<<"output">>, Payload, maps:get(<<"result">>, Payload, null)),
            Updated = Inst#{
                <<"status">> => <<"complete">>,
                <<"output">> => Output,
                <<"error">> => null,
                <<"completed_at">> => IsoNow,
                <<"sleep_until_ms">> => null,
                <<"waiting_event_type">> => null,
                <<"waiting_step">> => null,
                <<"updated_at">> => IsoNow,
                <<"updated_at_ms">> => NowMs
            },
            ets:insert(?INSTANCES_TAB, {Key, Updated}),
            {ok, format_instance_status(Key, Updated)};
        {error, Code, Msg} ->
            {error, Code, Msg}
    end.

%% --- fail ---

op_fail(Payload, Meta) ->
    case lookup_instance(Payload, Meta) of
        {ok, Key, Inst} ->
            NowMs = now_ms(),
            IsoNow = workerd_rpc_config:iso8601_from_ms(NowMs),
            ErrObj = normalize_error(maps:get(<<"error">>, Payload, Payload)),
            Updated = Inst#{
                <<"status">> => <<"errored">>,
                <<"error">> => ErrObj,
                <<"sleep_until_ms">> => null,
                <<"waiting_event_type">> => null,
                <<"waiting_step">> => null,
                <<"updated_at">> => IsoNow,
                <<"updated_at_ms">> => NowMs
            },
            ets:insert(?INSTANCES_TAB, {Key, Updated}),
            {ok, format_instance_status(Key, Updated)};
        {error, Code, Msg} ->
            {error, Code, Msg}
    end.

%% --- list_instances ---

op_list_instances(Payload, _Meta) ->
    WfFilter = pick_bin(Payload, [<<"workflow">>, <<"workflow_name">>, <<"workflowName">>], <<>>),
    StatusFilter = pick_bin(Payload, [<<"status">>], <<>>),
    Limit = max(1, min(1000, workerd_rpc_config:to_integer(maps:get(<<"limit">>, Payload, 100), 100))),
    All = [
        begin
            Inst1 = maybe_advance_sleep(Key, Inst),
            Inst1
        end
        || {Key, Inst} <- ets:tab2list(?INSTANCES_TAB)
    ],
    Filtered1 = case WfFilter of
        <<>> -> All;
        W -> [I || I <- All, maps:get(<<"workflow">>, I, <<>>) =:= W]
    end,
    Filtered2 = case StatusFilter of
        <<>> -> Filtered1;
        S -> [I || I <- Filtered1, maps:get(<<"status">>, I, <<>>) =:= S]
    end,
    Sorted = lists:sort(
        fun(A, B) ->
            {maps:get(<<"created_at_ms">>, A, 0), maps:get(<<"id">>, A, <<>>)} >=
                {maps:get(<<"created_at_ms">>, B, 0), maps:get(<<"id">>, B, <<>>)}
        end,
        Filtered2
    ),
    Page = lists:sublist(Sorted, Limit),
    {ok, #{
        <<"instances">> => [format_instance_summary(I) || I <- Page],
        <<"count">> => length(Page),
        <<"total">> => length(Sorted)
    }}.

%% --- list_workflows ---

op_list_workflows() ->
    Counts = lists:foldl(
        fun({{Wf, _Id}, Inst}, Acc) ->
            Status = maps:get(<<"status">>, Inst, <<"queued">>),
            Entry = maps:get(Wf, Acc, #{<<"total">> => 0, <<"running">> => 0, <<"complete">> => 0, <<"errored">> => 0}),
            Entry1 = Entry#{<<"total">> => maps:get(<<"total">>, Entry) + 1},
            Entry2 = case Status of
                <<"running">> -> Entry1#{<<"running">> => maps:get(<<"running">>, Entry1) + 1};
                <<"complete">> -> Entry1#{<<"complete">> => maps:get(<<"complete">>, Entry1) + 1};
                <<"errored">> -> Entry1#{<<"errored">> => maps:get(<<"errored">>, Entry1) + 1};
                _ -> Entry1
            end,
            Acc#{Wf => Entry2}
        end,
        #{},
        ets:tab2list(?INSTANCES_TAB)
    ),
    Defs = lists:map(
        fun({WfName, Def}) ->
            Stat = maps:get(WfName, Counts, #{<<"total">> => 0, <<"running">> => 0, <<"complete">> => 0, <<"errored">> => 0}),
            Def#{<<"instances">> => Stat}
        end,
        ets:tab2list(?DEFS_TAB)
    ),
    Sorted = lists:sort(
        fun(A, B) -> maps:get(<<"name">>, A, <<>>) =< maps:get(<<"name">>, B, <<>>) end,
        Defs
    ),
    {ok, #{
        <<"workflows">> => Sorted,
        <<"count">> => length(Sorted)
    }}.

%%%===================================================================
%%% Worker Dispatch (POST http://worker-<name>:8080/__workerd_workflow)
%%%===================================================================

maybe_dispatch_instance(Instance, Payload) ->
    case maps:get(<<"dispatch">>, Payload, true) of
        false ->
            ok;
        <<"false">> ->
            ok;
        _ ->
            case resolve_worker_target_url(Instance) of
                <<>> ->
                    ok;
                TargetUrl ->
                    spawn(fun() -> dispatch_to_worker(Instance, TargetUrl) end),
                    ok
            end
    end.

resolve_worker_target_url(Instance) ->
    case maps:get(<<"target_url">>, Instance, <<>>) of
        Url when is_binary(Url), Url =/= <<>> ->
            Url;
        _ ->
            ScriptName = maps:get(<<"script_name">>, Instance, <<>>),
            Ns = maps:get(<<"namespace">>, Instance, <<"default">>),
            case ScriptName of
                <<>> ->
                    <<>>;
                _ ->
                    try workerd_rpc_registry:route_resolve(Ns, ScriptName) of
                        {ok, Route} ->
                            maps:get(<<"service_url">>, Route, <<>>);
                        _ ->
                            <<>>
                    catch
                        _:_ -> <<>>
                    end
            end
    end.

dispatch_to_worker(Instance, BaseUrl) ->
    ensure_httpc(),
    WfName = maps:get(<<"workflow">>, Instance),
    Id = maps:get(<<"id">>, Instance),
    Key = {WfName, Id},
    NowMs = now_ms(),
    IsoNow = workerd_rpc_config:iso8601_from_ms(NowMs),
    case ets:lookup(?INSTANCES_TAB, Key) of
        [{_, CurInst}] ->
            CurStatus = maps:get(<<"status">>, CurInst),
            case CurStatus of
                S when S =:= <<"paused">>; S =:= <<"terminated">>; S =:= <<"complete">> ->
                    ok;
                _ ->
                    StartedAt = case maps:get(<<"started_at">>, CurInst, null) of
                        null -> IsoNow;
                        Existing -> Existing
                    end,
                    RunningInst = CurInst#{
                        <<"status">> => <<"running">>,
                        <<"started_at">> => StartedAt,
                        <<"updated_at">> => IsoNow,
                        <<"updated_at_ms">> => NowMs
                    },
                    ets:insert(?INSTANCES_TAB, {Key, RunningInst}),
                    Url = workflow_dispatch_url(BaseUrl),
                    Body = workerd_rpc_config:json_encode(#{
                        <<"workflow">> => WfName,
                        <<"id">> => Id,
                        <<"class_name">> => maps:get(<<"class_name">>, RunningInst, WfName),
                        <<"params">> => maps:get(<<"params">>, RunningInst, #{}),
                        <<"timestamp">> => maps:get(<<"created_at">>, RunningInst, IsoNow),
                        <<"steps">> => list_instance_steps(Key),
                        <<"events">> => get_events(Key)
                    }),
                    Headers = [
                        {"x-workerd-workflow", binary_to_list(WfName)},
                        {"x-workerd-workflow-instance", binary_to_list(Id)}
                    ],
                    case httpc:request(post, {binary_to_list(Url), Headers, "application/json", Body},
                                       [{timeout, ?HTTP_TIMEOUT_MS}, {connect_timeout, 5000}],
                                       [{body_format, binary}]) of
                        {ok, {{_, StatusCode, _}, _, RespBody}} when StatusCode >= 200, StatusCode < 300 ->
                            apply_worker_dispatch_response(Key, RespBody);
                        {ok, {{_, StatusCode, _}, _, RespBody}} ->
                            apply_worker_dispatch_error(Key, <<"http_error">>,
                                iolist_to_binary(io_lib:format("Worker workflow dispatch HTTP ~p: ~s", [StatusCode, RespBody])));
                        {error, Reason} ->
                            apply_worker_dispatch_error(Key, <<"dispatch_error">>,
                                iolist_to_binary(io_lib:format("Worker workflow dispatch failed: ~p", [Reason])))
                    end
            end;
        [] ->
            ok
    end.

workflow_dispatch_url(BaseUrl) ->
    Trimmed = string:trim(BaseUrl, trailing, "/"),
    case binary:match(Trimmed, <<"/__workerd_workflow">>) of
        nomatch -> <<Trimmed/binary, "/__workerd_workflow">>;
        _ -> Trimmed
    end.

apply_worker_dispatch_response(Key, RespBody) ->
    case ets:lookup(?INSTANCES_TAB, Key) of
        [{_, Inst}] ->
            case maps:get(<<"status">>, Inst) of
                S when S =:= <<"terminated">>; S =:= <<"paused">> ->
                    ok;
                _ ->
                    NowMs = now_ms(),
                    IsoNow = workerd_rpc_config:iso8601_from_ms(NowMs),
                    Parsed = case workerd_rpc_config:json_decode(RespBody) of
                        {ok, M} when is_map(M) -> M;
                        _ -> #{<<"output">> => RespBody}
                    end,
                    RespStatus = pick_bin(Parsed, [<<"status">>], <<>>),
                    case RespStatus of
                        <<"waiting">> ->
                            Updated = Inst#{
                                <<"status">> => <<"waiting">>,
                                <<"updated_at">> => IsoNow,
                                <<"updated_at_ms">> => NowMs
                            },
                            ets:insert(?INSTANCES_TAB, {Key, Updated});
                        <<"sleeping">> ->
                            WakeAtMs = case maps:get(<<"wake_at_ms">>, Parsed, undefined) of
                                W when is_integer(W) -> W;
                                _ -> maps:get(<<"sleep_until_ms">>, Inst, null)
                            end,
                            Updated = Inst#{
                                <<"status">> => <<"waiting">>,
                                <<"sleep_until_ms">> => WakeAtMs,
                                <<"updated_at">> => IsoNow,
                                <<"updated_at_ms">> => NowMs
                            },
                            ets:insert(?INSTANCES_TAB, {Key, Updated});
                        <<"paused">> ->
                            Updated = Inst#{
                                <<"status">> => <<"paused">>,
                                <<"paused_at">> => IsoNow,
                                <<"updated_at">> => IsoNow,
                                <<"updated_at_ms">> => NowMs
                            },
                            ets:insert(?INSTANCES_TAB, {Key, Updated});
                        <<"errored">> ->
                            ErrObj = normalize_error(maps:get(<<"error">>, Parsed, Parsed)),
                            Updated = Inst#{
                                <<"status">> => <<"errored">>,
                                <<"error">> => ErrObj,
                                <<"updated_at">> => IsoNow,
                                <<"updated_at_ms">> => NowMs
                            },
                            ets:insert(?INSTANCES_TAB, {Key, Updated});
                        _ ->
                            case maps:get(<<"error">>, Parsed, null) of
                                null ->
                                    Output = maps:get(<<"output">>, Parsed, maps:get(<<"result">>, Parsed, Parsed)),
                                    Updated = Inst#{
                                        <<"status">> => <<"complete">>,
                                        <<"output">> => Output,
                                        <<"error">> => null,
                                        <<"completed_at">> => IsoNow,
                                        <<"sleep_until_ms">> => null,
                                        <<"waiting_event_type">> => null,
                                        <<"waiting_step">> => null,
                                        <<"updated_at">> => IsoNow,
                                        <<"updated_at_ms">> => NowMs
                                    },
                                    ets:insert(?INSTANCES_TAB, {Key, Updated});
                                ErrVal ->
                                    Updated = Inst#{
                                        <<"status">> => <<"errored">>,
                                        <<"error">> => normalize_error(ErrVal),
                                        <<"updated_at">> => IsoNow,
                                        <<"updated_at_ms">> => NowMs
                                    },
                                    ets:insert(?INSTANCES_TAB, {Key, Updated})
                            end
                    end
            end;
        [] ->
            ok
    end.

apply_worker_dispatch_error(Key, Name, Msg) ->
    case ets:lookup(?INSTANCES_TAB, Key) of
        [{_, Inst}] ->
            case maps:get(<<"status">>, Inst) of
                S when S =:= <<"terminated">>; S =:= <<"paused">>; S =:= <<"complete">> ->
                    ok;
                _ ->
                    NowMs = now_ms(),
                    IsoNow = workerd_rpc_config:iso8601_from_ms(NowMs),
                    Updated = Inst#{
                        <<"status">> => <<"errored">>,
                        <<"error">> => #{<<"name">> => Name, <<"message">> => Msg},
                        <<"updated_at">> => IsoNow,
                        <<"updated_at_ms">> => NowMs
                    },
                    ets:insert(?INSTANCES_TAB, {Key, Updated})
            end;
        [] ->
            ok
    end.

%%%===================================================================
%%% Optional External Temporal / HTTP Override Connector
%%%===================================================================

resolve_external_endpoint(Meta) ->
    Cfg = workerd_rpc_config:ensure_map(maps:get(<<"config">>, Meta, workerd_rpc_config:binding_config(<<"workflows">>))),
    Endpoint = case first_non_empty_env(["BINDING_WORKFLOWS_ENDPOINT"]) of
        undefined -> pick_bin(Cfg, [<<"endpoint">>, <<"url">>], <<>>);
        Val -> list_to_binary(Val)
    end,
    case string:trim(Endpoint) of
        <<>> ->
            none;
        CleanEndpoint ->
            Provider = active_provider(Cfg),
            Token = case first_non_empty_env(["BINDING_WORKFLOWS_TOKEN", "BINDING_WORKFLOWS_API_KEY"]) of
                undefined -> pick_bin(Cfg, [<<"token">>, <<"apiKey">>, <<"api_key">>], <<>>);
                Tok -> list_to_binary(Tok)
            end,
            {ok, string:trim(CleanEndpoint, trailing, "/"), Provider, Token}
    end.

active_provider(Cfg0) ->
    Cfg = case map_size(Cfg0) of
        0 -> workerd_rpc_config:binding_config(<<"workflows">>);
        _ -> Cfg0
    end,
    Raw = case first_non_empty_env(["BINDING_WORKFLOWS_PROVIDER"]) of
        undefined -> pick_bin(Cfg, [<<"provider">>], <<>>);
        Val -> list_to_binary(Val)
    end,
    HasEndpoint = first_non_empty_env(["BINDING_WORKFLOWS_ENDPOINT"]) =/= undefined orelse
                  pick_bin(Cfg, [<<"endpoint">>, <<"url">>], <<>>) =/= <<>>,
    case {string:lowercase(string:trim(Raw)), HasEndpoint} of
        {<<>>, true} -> <<"temporal">>;
        {<<>>, false} -> <<"native">>;
        {<<"native">>, true} -> <<"http">>;
        {P, _} -> P
    end.

backend_label(<<"native">>) -> <<"erlang_ets">>;
backend_label(Other) -> Other.

forward_to_external(Endpoint, Provider, Token, OpBin, Payload, Meta) ->
    ensure_httpc(),
    Url = <<Endpoint/binary, "/workflows/", OpBin/binary>>,
    BaseHeaders = [
        {"x-workerd-workflows-provider", binary_to_list(Provider)},
        {"accept", "application/json"}
    ],
    Headers = case Token of
        <<>> -> BaseHeaders;
        _ -> [{"authorization", "Bearer " ++ binary_to_list(Token)} | BaseHeaders]
    end,
    ReqBody = workerd_rpc_config:json_encode(#{
        <<"op">> => OpBin,
        <<"provider">> => Provider,
        <<"payload">> => Payload,
        <<"workflow">> => extract_workflow_name(Payload, Meta),
        <<"worker">> => maps:get(<<"worker">>, Meta, <<>>),
        <<"namespace">> => maps:get(<<"namespace">>, Meta, <<"default">>)
    }),
    case httpc:request(post, {binary_to_list(Url), Headers, "application/json", ReqBody},
                       [{timeout, ?HTTP_TIMEOUT_MS}, {connect_timeout, 5000}],
                       [{body_format, binary}]) of
        {ok, {{_, Status, _}, _, RespBody}} when Status >= 200, Status < 300 ->
            case workerd_rpc_config:json_decode(RespBody) of
                {ok, #{<<"ok">> := false, <<"error">> := ErrMap}} when is_map(ErrMap) ->
                    Code = pick_bin(ErrMap, [<<"code">>], <<"downstream_error">>),
                    Msg = pick_bin(ErrMap, [<<"message">>], <<"External workflow engine returned error">>),
                    {error, Code, Msg};
                {ok, #{<<"ok">> := true, <<"result">> := Res}} ->
                    {ok, Res};
                {ok, Decoded} ->
                    {ok, Decoded};
                _ ->
                    {ok, #{<<"raw">> => RespBody}}
            end;
        {ok, {{_, Status, _}, _, RespBody}} ->
            case workerd_rpc_config:json_decode(RespBody) of
                {ok, #{<<"error">> := ErrMap}} when is_map(ErrMap) ->
                    Code = pick_bin(ErrMap, [<<"code">>], <<"downstream_error">>),
                    Msg = pick_bin(ErrMap, [<<"message">>], RespBody),
                    {error, Code, Msg};
                _ ->
                    {error, <<"downstream_error">>,
                     iolist_to_binary(io_lib:format("External workflows endpoint returned HTTP ~p: ~s", [Status, RespBody]))}
            end;
        {error, Reason} ->
            {error, <<"downstream_unreachable">>,
             iolist_to_binary(io_lib:format("External workflows endpoint unreachable: ~p", [Reason]))}
    end.

%%%===================================================================
%%% Sleep Timer & Mailbox Helpers
%%%===================================================================

schedule_sleep_wakeup({WfName, Id} = Key, StepName, WakeAtMs, SleepMs) ->
    %% Cap individual Erlang timer chunk to 24h to stay well inside timer limits
    Delay = min(SleepMs, 86400000),
    spawn(fun() ->
        timer:sleep(Delay),
        wake_sleeping_instance(Key, {WfName, Id, StepName}, WakeAtMs)
    end),
    ok.

wake_sleeping_instance(Key, StepKey, WakeAtMs) ->
    case ets:whereis(?INSTANCES_TAB) of
        undefined -> ok;
        _ ->
            NowMs = now_ms(),
            if
                NowMs < WakeAtMs ->
                    ok;
                true ->
                    IsoNow = workerd_rpc_config:iso8601_from_ms(NowMs),
                    case ets:lookup(?STEPS_TAB, StepKey) of
                        [{_, #{<<"status">> := <<"sleeping">>} = Step}] ->
                            Done = Step#{
                                <<"status">> => <<"completed">>,
                                <<"updated_at">> => IsoNow,
                                <<"updated_at_ms">> => NowMs
                            },
                            ets:insert(?STEPS_TAB, {StepKey, Done});
                        _ ->
                            ok
                    end,
                    case ets:lookup(?INSTANCES_TAB, Key) of
                        [{_, #{<<"status">> := <<"waiting">>, <<"sleep_until_ms">> := W} = Inst}]
                          when is_integer(W), W =< NowMs ->
                            Updated = Inst#{
                                <<"status">> => <<"running">>,
                                <<"sleep_until_ms">> => null,
                                <<"waiting_step">> => null,
                                <<"updated_at">> => IsoNow,
                                <<"updated_at_ms">> => NowMs
                            },
                            ets:insert(?INSTANCES_TAB, {Key, Updated}),
                            maybe_dispatch_instance(Updated, #{});
                        _ ->
                            ok
                    end
            end
    end.

maybe_advance_sleep({WfName, Id} = Key, #{<<"status">> := <<"waiting">>, <<"sleep_until_ms">> := WakeAtMs} = Inst)
  when is_integer(WakeAtMs) ->
    NowMs = now_ms(),
    case WakeAtMs =< NowMs of
        true ->
            IsoNow = workerd_rpc_config:iso8601_from_ms(NowMs),
            case maps:get(<<"waiting_step">>, Inst, null) of
                StepName when is_binary(StepName), StepName =/= <<>> ->
                    case ets:lookup(?STEPS_TAB, {WfName, Id, StepName}) of
                        [{_, #{<<"status">> := <<"sleeping">>} = Step}] ->
                            ets:insert(?STEPS_TAB, {{WfName, Id, StepName}, Step#{
                                <<"status">> => <<"completed">>,
                                <<"updated_at">> => IsoNow,
                                <<"updated_at_ms">> => NowMs
                            }});
                        _ -> ok
                    end;
                _ -> ok
            end,
            Updated = Inst#{
                <<"status">> => <<"running">>,
                <<"sleep_until_ms">> => null,
                <<"waiting_step">> => null,
                <<"updated_at">> => IsoNow,
                <<"updated_at_ms">> => NowMs
            },
            ets:insert(?INSTANCES_TAB, {Key, Updated}),
            Updated;
        false ->
            Inst
    end;
maybe_advance_sleep(_Key, Inst) ->
    Inst.

mark_instance_awake(Key, Inst, NowMs, IsoNow) ->
    StartedAt = case maps:get(<<"started_at">>, Inst, null) of
        null -> IsoNow;
        Existing -> Existing
    end,
    Updated = Inst#{
        <<"status">> => <<"running">>,
        <<"started_at">> => StartedAt,
        <<"sleep_until_ms">> => null,
        <<"waiting_event_type">> => null,
        <<"waiting_step">> => null,
        <<"updated_at">> => IsoNow,
        <<"updated_at_ms">> => NowMs
    },
    ets:insert(?INSTANCES_TAB, {Key, Updated}),
    Updated.

fulfill_waiting_event_step({WfName, Id} = Key, StepName, EventType, Event, NowMs, IsoNow)
  when is_binary(StepName), StepName =/= <<>> ->
    Seq = step_seq_for(Key, StepName),
    Step = #{
        <<"name">> => StepName,
        <<"kind">> => <<"waitForEvent">>,
        <<"status">> => <<"completed">>,
        <<"result">> => Event,
        <<"error">> => null,
        <<"attempts">> => 1,
        <<"seq">> => Seq,
        <<"wake_at_ms">> => null,
        <<"event_type">> => EventType,
        <<"updated_at">> => IsoNow,
        <<"updated_at_ms">> => NowMs
    },
    ets:insert(?STEPS_TAB, {{WfName, Id, StepName}, Step}),
    ok;
fulfill_waiting_event_step(_Key, _StepName, _EventType, _Event, _NowMs, _IsoNow) ->
    ok.

get_events(Key) ->
    case ets:lookup(?EVENTS_TAB, Key) of
        [{_, List}] when is_list(List) -> List;
        _ -> []
    end.

pop_matching_event(Key, EventType) ->
    Events = get_events(Key),
    case take_first_event(Events, EventType, []) of
        {ok, Found, Remaining} ->
            ets:insert(?EVENTS_TAB, {Key, Remaining}),
            {ok, Found};
        not_found ->
            not_found
    end.

take_first_event([], _EventType, _Acc) ->
    not_found;
take_first_event([#{<<"type">> := T} = Ev | Rest], EventType, Acc) when T =:= EventType ->
    {ok, Ev, lists:reverse(Acc) ++ Rest};
take_first_event([Ev | Rest], EventType, Acc) ->
    take_first_event(Rest, EventType, [Ev | Acc]).

%%%===================================================================
%%% Duration & Timestamp Parsing
%%%===================================================================

compute_wake_at_ms(Payload, NowMs) ->
    case maps:find(<<"wake_at_ms">>, Payload) of
        {ok, W} when is_integer(W) ->
            {ok, W};
        _ ->
            case maps:find(<<"timestamp">>, Payload) of
                {ok, Ts} when Ts =/= null, Ts =/= undefined, Ts =/= <<>> ->
                    parse_timestamp_ms(Ts);
                _ ->
                    case maps:find(<<"duration_ms">>, Payload) of
                        {ok, D} when is_integer(D), D >= 0 ->
                            {ok, NowMs + D};
                        _ ->
                            case maps:find(<<"duration">>, Payload) of
                                {ok, Dur} ->
                                    case parse_duration_ms(Dur) of
                                        {ok, Ms} -> {ok, NowMs + Ms};
                                        Err -> Err
                                    end;
                                error ->
                                    {error, <<"invalid_duration">>,
                                     <<"step_sleep requires 'duration', 'duration_ms', 'timestamp', or 'wake_at_ms'">>}
                            end
                    end
            end
    end.

parse_timestamp_ms(Ts) when is_integer(Ts) ->
    {ok, Ts};
parse_timestamp_ms(Ts) when is_float(Ts) ->
    {ok, trunc(Ts)};
parse_timestamp_ms(Ts) when is_binary(Ts) ->
    Trimmed = string:trim(Ts),
    try binary_to_integer(Trimmed) of
        N -> {ok, N}
    catch
        _:_ ->
            try calendar:rfc3339_to_system_time(binary_to_list(Trimmed), [{unit, millisecond}]) of
                Ms -> {ok, Ms}
            catch
                _:_ ->
                    {error, <<"invalid_timestamp">>, <<"Invalid timestamp: ", Trimmed/binary>>}
            end
    end;
parse_timestamp_ms(Ts) when is_list(Ts) ->
    parse_timestamp_ms(list_to_binary(Ts));
parse_timestamp_ms(_) ->
    {error, <<"invalid_timestamp">>, <<"Invalid timestamp value">>}.

parse_duration_ms(N) when is_integer(N), N >= 0 ->
    {ok, N};
parse_duration_ms(F) when is_float(F), F >= 0 ->
    {ok, trunc(F)};
parse_duration_ms(Bin) when is_binary(Bin) ->
    Trimmed = string:lowercase(string:trim(Bin)),
    case re:run(Trimmed, "^([0-9]+(?:\\.[0-9]+)?)\\s*([a-z]*)$", [{capture, all_but_first, binary}]) of
        {match, [NumBin, UnitBin]} ->
            Num = parse_number(NumBin),
            case unit_multiplier(UnitBin) of
                {ok, Mult} -> {ok, trunc(Num * Mult)};
                error -> {error, <<"invalid_duration">>, <<"Unsupported duration unit: ", UnitBin/binary>>}
            end;
        nomatch ->
            {error, <<"invalid_duration">>, <<"Invalid duration format: ", Trimmed/binary>>}
    end;
parse_duration_ms(List) when is_list(List) ->
    parse_duration_ms(list_to_binary(List));
parse_duration_ms(_) ->
    {error, <<"invalid_duration">>, <<"Invalid duration value">>}.

parse_number(Bin) ->
    case binary:match(Bin, <<".">>) of
        nomatch -> float(binary_to_integer(Bin));
        _ -> binary_to_float(Bin)
    end.

unit_multiplier(<<>>) -> {ok, 1};
unit_multiplier(<<"ms">>) -> {ok, 1};
unit_multiplier(<<"millisecond">>) -> {ok, 1};
unit_multiplier(<<"milliseconds">>) -> {ok, 1};
unit_multiplier(<<"s">>) -> {ok, 1000};
unit_multiplier(<<"sec">>) -> {ok, 1000};
unit_multiplier(<<"secs">>) -> {ok, 1000};
unit_multiplier(<<"second">>) -> {ok, 1000};
unit_multiplier(<<"seconds">>) -> {ok, 1000};
unit_multiplier(<<"m">>) -> {ok, 60000};
unit_multiplier(<<"min">>) -> {ok, 60000};
unit_multiplier(<<"mins">>) -> {ok, 60000};
unit_multiplier(<<"minute">>) -> {ok, 60000};
unit_multiplier(<<"minutes">>) -> {ok, 60000};
unit_multiplier(<<"h">>) -> {ok, 3600000};
unit_multiplier(<<"hr">>) -> {ok, 3600000};
unit_multiplier(<<"hrs">>) -> {ok, 3600000};
unit_multiplier(<<"hour">>) -> {ok, 3600000};
unit_multiplier(<<"hours">>) -> {ok, 3600000};
unit_multiplier(<<"d">>) -> {ok, 86400000};
unit_multiplier(<<"day">>) -> {ok, 86400000};
unit_multiplier(<<"days">>) -> {ok, 86400000};
unit_multiplier(<<"w">>) -> {ok, 604800000};
unit_multiplier(<<"week">>) -> {ok, 604800000};
unit_multiplier(<<"weeks">>) -> {ok, 604800000};
unit_multiplier(_) -> error.

%%%===================================================================
%%% Data Builders, Lookups & Formatting
%%%===================================================================

build_new_instance(WfName, Id, Payload, Meta) ->
    NowMs = now_ms(),
    IsoNow = workerd_rpc_config:iso8601_from_ms(NowMs),
    ClassName = pick_bin(Payload, [<<"class_name">>, <<"className">>], WfName),
    ScriptName = pick_bin(Payload, [<<"script_name">>, <<"scriptName">>, <<"worker">>],
                          maps:get(<<"worker">>, Meta, <<>>)),
    Namespace = pick_bin(Payload, [<<"namespace">>], maps:get(<<"namespace">>, Meta, <<"default">>)),
    TargetUrl = pick_bin(Payload, [<<"target_url">>, <<"targetUrl">>], <<>>),
    Params = maps:get(<<"params">>, Payload, #{}),
    #{
        <<"id">> => Id,
        <<"workflow">> => WfName,
        <<"class_name">> => ClassName,
        <<"script_name">> => ScriptName,
        <<"namespace">> => Namespace,
        <<"target_url">> => TargetUrl,
        <<"status">> => <<"queued">>,
        <<"params">> => Params,
        <<"output">> => null,
        <<"error">> => null,
        <<"created_at">> => IsoNow,
        <<"updated_at">> => IsoNow,
        <<"created_at_ms">> => NowMs,
        <<"updated_at_ms">> => NowMs,
        <<"started_at">> => null,
        <<"completed_at">> => null,
        <<"paused_at">> => null,
        <<"terminated_at">> => null,
        <<"sleep_until_ms">> => null,
        <<"waiting_event_type">> => null,
        <<"waiting_step">> => null,
        <<"run_count">> => 1
    }.

upsert_workflow_def(WfName, Instance) ->
    NowIso = maps:get(<<"updated_at">>, Instance),
    Def = case ets:lookup(?DEFS_TAB, WfName) of
        [{_, Existing}] ->
            Existing#{
                <<"class_name">> => maps:get(<<"class_name">>, Instance, maps:get(<<"class_name">>, Existing, WfName)),
                <<"script_name">> => maps:get(<<"script_name">>, Instance, maps:get(<<"script_name">>, Existing, <<>>)),
                <<"namespace">> => maps:get(<<"namespace">>, Instance, <<"default">>),
                <<"updated_at">> => NowIso
            };
        [] ->
            #{
                <<"name">> => WfName,
                <<"class_name">> => maps:get(<<"class_name">>, Instance, WfName),
                <<"script_name">> => maps:get(<<"script_name">>, Instance, <<>>),
                <<"namespace">> => maps:get(<<"namespace">>, Instance, <<"default">>),
                <<"created_at">> => NowIso,
                <<"updated_at">> => NowIso
            }
    end,
    ets:insert(?DEFS_TAB, {WfName, Def}),
    ok.

lookup_instance(Payload, Meta) ->
    Id = pick_bin(Payload, [<<"id">>, <<"instance_id">>, <<"instanceId">>], <<>>),
    case Id of
        <<>> ->
            {error, <<"missing_instance_id">>, <<"Workflow instance 'id' is required">>};
        _ ->
            ExplicitWf = pick_bin(Payload, [<<"workflow">>, <<"workflow_name">>, <<"workflowName">>], <<>>),
            WfName = case ExplicitWf of
                <<>> -> extract_workflow_name(Payload, Meta);
                W -> W
            end,
            Key = {WfName, Id},
            case ets:lookup(?INSTANCES_TAB, Key) of
                [{_, Inst}] ->
                    {ok, Key, Inst};
                [] when ExplicitWf =:= <<>> ->
                    case find_instance_by_id(Id) of
                        {ok, FoundKey, Inst} -> {ok, FoundKey, Inst};
                        not_found -> {error, <<"not_found">>, <<"Workflow instance '", Id/binary, "' not found">>}
                    end;
                [] ->
                    {error, <<"not_found">>,
                     <<"Workflow instance '", Id/binary, "' not found in workflow '", WfName/binary, "'">>}
            end
    end.

find_instance_by_id(Id) ->
    Matches = [{K, Inst} || {{_Wf, InstId} = K, Inst} <- ets:tab2list(?INSTANCES_TAB), InstId =:= Id],
    case Matches of
        [{Key, Inst} | _] -> {ok, Key, Inst};
        [] -> not_found
    end.

read_instance_or(Key, Fallback) ->
    case ets:lookup(?INSTANCES_TAB, Key) of
        [{_, Inst}] -> Inst;
        [] -> Fallback
    end.

list_instance_steps({WfName, Id}) ->
    Steps = [
        Step || {{W, I, _StepName}, Step} <- ets:tab2list(?STEPS_TAB),
        W =:= WfName, I =:= Id
    ],
    lists:sort(
        fun(A, B) -> maps:get(<<"seq">>, A, 0) =< maps:get(<<"seq">>, B, 0) end,
        Steps
    ).

delete_instance_steps({WfName, Id}) ->
    Keys = [
        {W, I, S} || {{W, I, S}, _} <- ets:tab2list(?STEPS_TAB),
        W =:= WfName, I =:= Id
    ],
    lists:foreach(fun(K) -> ets:delete(?STEPS_TAB, K) end, Keys),
    ok.

step_seq_for({WfName, Id} = Key, StepName) ->
    case ets:lookup(?STEPS_TAB, {WfName, Id, StepName}) of
        [{_, #{<<"seq">> := Seq}}] ->
            Seq;
        _ ->
            ets:update_counter(?SEQ_TAB, Key, {2, 1}, {Key, 0})
    end.

format_instance_summary(Inst) ->
    #{
        <<"id">> => maps:get(<<"id">>, Inst),
        <<"workflow">> => maps:get(<<"workflow">>, Inst),
        <<"status">> => maps:get(<<"status">>, Inst),
        <<"created_at">> => maps:get(<<"created_at">>, Inst),
        <<"updated_at">> => maps:get(<<"updated_at">>, Inst),
        <<"run_count">> => maps:get(<<"run_count">>, Inst, 1)
    }.

format_instance_detail(Key, Inst) ->
    Base = format_instance_status(Key, Inst),
    Base#{
        <<"class_name">> => maps:get(<<"class_name">>, Inst, <<>>),
        <<"script_name">> => maps:get(<<"script_name">>, Inst, <<>>),
        <<"namespace">> => maps:get(<<"namespace">>, Inst, <<"default">>),
        <<"params">> => maps:get(<<"params">>, Inst, #{}),
        <<"run_count">> => maps:get(<<"run_count">>, Inst, 1)
    }.

format_instance_status(Key, Inst) ->
    Steps = list_instance_steps(Key),
    Events = get_events(Key),
    #{
        <<"id">> => maps:get(<<"id">>, Inst),
        <<"workflow">> => maps:get(<<"workflow">>, Inst),
        <<"status">> => maps:get(<<"status">>, Inst),
        <<"error">> => maps:get(<<"error">>, Inst, null),
        <<"output">> => maps:get(<<"output">>, Inst, null),
        <<"steps">> => Steps,
        <<"pending_events">> => length(Events),
        <<"sleep_until_ms">> => maps:get(<<"sleep_until_ms">>, Inst, null),
        <<"waiting_event_type">> => maps:get(<<"waiting_event_type">>, Inst, null),
        <<"created_at">> => maps:get(<<"created_at">>, Inst),
        <<"updated_at">> => maps:get(<<"updated_at">>, Inst),
        <<"started_at">> => maps:get(<<"started_at">>, Inst, null),
        <<"completed_at">> => maps:get(<<"completed_at">>, Inst, null)
    }.

extract_workflow_name(Payload, Meta) ->
    case pick_bin(Payload, [<<"workflow">>, <<"workflow_name">>, <<"workflowName">>, <<"name">>], <<>>) of
        <<>> ->
            pick_bin(Meta, [<<"workflow">>, <<"workflow_name">>, <<"binding_name">>], <<"default">>);
        Name ->
            Name
    end.

validate_instance_id(Id) when byte_size(Id) =:= 0 ->
    {error, <<"invalid_instance_id">>, <<"Workflow instance id cannot be empty">>};
validate_instance_id(Id) when byte_size(Id) > ?MAX_ID_LEN ->
    {error, <<"invalid_instance_id">>, <<"Workflow instance id exceeds maximum length of 100 characters">>};
validate_instance_id(Id) ->
    case re:run(Id, "^[A-Za-z0-9_.:-]+$") of
        {match, _} -> ok;
        nomatch -> {error, <<"invalid_instance_id">>, <<"Workflow instance id contains unsupported characters">>}
    end.

normalize_error(Err) when is_map(Err) ->
    Name = pick_bin(Err, [<<"name">>, <<"code">>], <<"Error">>),
    Msg = pick_bin(Err, [<<"message">>, <<"error">>], <<"Workflow execution failed">>),
    #{<<"name">> => Name, <<"message">> => Msg};
normalize_error(Err) when is_binary(Err) ->
    #{<<"name">> => <<"Error">>, <<"message">> => Err};
normalize_error(Err) ->
    #{<<"name">> => <<"Error">>, <<"message">> => workerd_rpc_config:to_binary(Err)}.

%%%===================================================================
%%% ETS & General Utilities
%%%===================================================================

ensure_tables() ->
    ensure_ets(?DEFS_TAB, [named_table, public, set, {read_concurrency, true}]),
    ensure_ets(?INSTANCES_TAB, [named_table, public, set, {read_concurrency, true}]),
    ensure_ets(?STEPS_TAB, [named_table, public, set, {read_concurrency, true}]),
    ensure_ets(?EVENTS_TAB, [named_table, public, set, {read_concurrency, true}]),
    ensure_ets(?SEQ_TAB, [named_table, public, set, {write_concurrency, true}]),
    ok.

ensure_ets(Name, Opts) ->
    case ets:whereis(Name) of
        undefined ->
            try ets:new(Name, Opts) of
                _ -> ok
            catch
                error:badarg -> ok
            end;
        _ ->
            ok
    end.

reset_state() ->
    ensure_tables(),
    ets:delete_all_objects(?DEFS_TAB),
    ets:delete_all_objects(?INSTANCES_TAB),
    ets:delete_all_objects(?STEPS_TAB),
    ets:delete_all_objects(?EVENTS_TAB),
    ets:delete_all_objects(?SEQ_TAB),
    ok.

ets_size(Tab) ->
    case ets:whereis(Tab) of
        undefined -> 0;
        _ -> ets:info(Tab, size)
    end.

ensure_httpc() ->
    _ = application:ensure_all_started(inets),
    _ = application:ensure_all_started(ssl),
    ok.

generate_uuid() ->
    <<A:32, B:16, C:12, D:14, E:48, _:6>> = crypto:strong_rand_bytes(16),
    iolist_to_binary(io_lib:format(
        "~8.16.0b-~4.16.0b-4~3.16.0b-~4.16.0b-~12.16.0b",
        [A, B, C, (D bor 16#8000) band 16#bfff, E]
    )).

now_ms() ->
    erlang:system_time(millisecond).

first_non_empty_env([]) ->
    undefined;
first_non_empty_env([Key | Rest]) ->
    case os:getenv(Key) of
        false -> first_non_empty_env(Rest);
        "" -> first_non_empty_env(Rest);
        Val ->
            case string:trim(Val) of
                "" -> first_non_empty_env(Rest);
                Trimmed -> Trimmed
            end
    end.

pick_bin(Map, Keys, Default) ->
    case pick_val(Map, Keys, undefined) of
        undefined -> Default;
        null -> Default;
        <<>> -> Default;
        "" -> Default;
        Val -> string:trim(workerd_rpc_config:to_binary(Val))
    end.

pick_val(_Map, [], Default) ->
    Default;
pick_val(Map, [K | Rest], Default) ->
    case maps:find(K, Map) of
        {ok, V} when V =/= undefined, V =/= null -> V;
        _ -> pick_val(Map, Rest, Default)
    end.
