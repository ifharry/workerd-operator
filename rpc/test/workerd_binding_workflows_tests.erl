-module(workerd_binding_workflows_tests).
-include_lib("eunit/include/eunit.hrl").

%%%===================================================================
%%% Unit Tests (Duration Parsing & Info Contract)
%%%===================================================================

duration_parsing_test() ->
    ?assertEqual({ok, 250}, workerd_binding_workflows:parse_duration_ms(250)),
    ?assertEqual({ok, 150}, workerd_binding_workflows:parse_duration_ms(<<"150 ms">>)),
    ?assertEqual({ok, 500}, workerd_binding_workflows:parse_duration_ms(<<"500ms">>)),
    ?assertEqual({ok, 5000}, workerd_binding_workflows:parse_duration_ms(<<"5 seconds">>)),
    ?assertEqual({ok, 1000}, workerd_binding_workflows:parse_duration_ms(<<"1 second">>)),
    ?assertEqual({ok, 120000}, workerd_binding_workflows:parse_duration_ms(<<"2 minutes">>)),
    ?assertEqual({ok, 3600000}, workerd_binding_workflows:parse_duration_ms(<<"1 hour">>)),
    ?assertEqual({ok, 86400000}, workerd_binding_workflows:parse_duration_ms(<<"1 day">>)),
    ?assertEqual({ok, 604800000}, workerd_binding_workflows:parse_duration_ms(<<"1 week">>)),
    ?assertMatch({error, <<"invalid_duration">>, _}, workerd_binding_workflows:parse_duration_ms(<<"abc">>)),
    ?assertMatch({error, <<"invalid_duration">>, _}, workerd_binding_workflows:parse_duration_ms(<<"10 fortnights">>)).

info_contract_test() ->
    clear_env(),
    Info = workerd_binding_workflows:info(),
    ?assertEqual(<<"workflows">>, maps:get(key, Info)),
    ?assertEqual([<<"workflow">>], maps:get(wrangler_types, Info)),
    ?assertEqual(true, maps:get(default_enabled, Info)),
    ?assertEqual(false, maps:get(requires_downstream, Info)),
    ?assertEqual(true, maps:get(downstream_configured, Info)),
    ?assertEqual(<<"native">>, maps:get(downstream_provider, Info)).

%%%===================================================================
%%% End-to-End Native Binding & HTTP Server Test Suite
%%%===================================================================

workflows_binding_test_() ->
    {setup,
     fun() ->
         clear_env(),
         _ = application:load(workerd_rpc),
         application:set_env(workerd_rpc, tcp_port, 0),
         application:set_env(workerd_rpc, http_port, 0),
         application:set_env(workerd_rpc, auth_token, <<>>),
         application:set_env(workerd_rpc, federation_peers, []),
         {ok, _} = application:ensure_all_started(workerd_rpc),
         workerd_binding_workflows:reset_state(),
         #{
             tcp_port => workerd_rpc_tcp:port(),
             http_port => workerd_rpc_http:port()
         }
     end,
     fun(_Ctx) ->
         clear_env(),
         workerd_binding_workflows:reset_state(),
         application:stop(workerd_rpc)
     end,
     fun(Ctx) ->
         [
             {"Auto-discovery in catalog & BINDING_WORKFLOWS_ENABLED gating",
              fun() -> test_autodiscovery_and_gating(Ctx) end},
             {"Instance create, create_batch, get, pause, resume, terminate, restart & listings",
              fun() -> test_instance_lifecycle(Ctx) end},
             {"Durable step checkpointing: step_do, step_sleep & step_wait_for_event",
              fun() -> test_step_checkpointing_sleep_and_events(Ctx) end},
             {"Live Worker HTTP dispatch to /__workerd_workflow",
              fun() -> test_live_worker_dispatch(Ctx) end},
             {"Optional BINDING_WORKFLOWS_ENDPOINT Temporal/HTTP downstream override",
              fun() -> test_external_temporal_override(Ctx) end}
         ]
     end}.

test_autodiscovery_and_gating(#{http_port := HttpPort}) ->
    clear_env(),
    {ok, Entry} = workerd_native_bindings:get_binding(<<"workflows">>),
    ?assertEqual(<<"workflows">>, maps:get(<<"key">>, Entry)),
    ?assertEqual(<<"workflow">>, maps:get(<<"wrangler_type">>, Entry)),
    ?assertEqual(true, maps:get(<<"implemented">>, Entry)),
    ?assertEqual(true, maps:get(<<"enabled">>, Entry)),
    ?assertEqual(false, maps:get(<<"requires_downstream">>, Entry)),
    ?assertEqual(true, maps:get(<<"downstream_configured">>, Entry)),
    ?assertEqual(<<"native">>, maps:get(<<"downstream_provider">>, Entry)),

    %% Lookup via Wrangler metadata type "workflow" also resolves
    {ok, ByType} = workerd_native_bindings:get_binding(<<"workflow">>),
    ?assertEqual(<<"workflows">>, maps:get(<<"key">>, ByType)),

    %% Disabled via BINDING_WORKFLOWS_ENABLED=false returns HTTP 403
    true = os:putenv("BINDING_WORKFLOWS_ENABLED", "false"),
    try
        {403, ErrResp} = http_post(HttpPort, "/rpc/v1/native/workflows/list_workflows", #{}),
        ?assertEqual(false, maps:get(<<"ok">>, ErrResp)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, ErrResp)))
    after
        clear_env()
    end.

test_instance_lifecycle(#{http_port := HttpPort}) ->
    workerd_binding_workflows:reset_state(),

    %% 1. Create with explicit ID & params
    {200, C1} = http_post(HttpPort, "/rpc/v1/native/workflows/create", #{
        <<"workflow">> => <<"order-pipeline">>,
        <<"class_name">> => <<"OrderPipeline">>,
        <<"id">> => <<"ord-100">>,
        <<"params">> => #{<<"orderId">> => 100, <<"amount">> => 49.95},
        <<"dispatch">> => false
    }),
    ?assertEqual(true, maps:get(<<"ok">>, C1)),
    R1 = maps:get(<<"result">>, C1),
    ?assertEqual(<<"ord-100">>, maps:get(<<"id">>, R1)),
    ?assertEqual(<<"order-pipeline">>, maps:get(<<"workflow">>, R1)),
    ?assertEqual(<<"queued">>, maps:get(<<"status">>, R1)),

    %% Duplicate ID is rejected
    {400, Dup} = http_post(HttpPort, "/rpc/v1/native/workflows/create", #{
        <<"workflow">> => <<"order-pipeline">>,
        <<"id">> => <<"ord-100">>
    }),
    ?assertEqual(false, maps:get(<<"ok">>, Dup)),
    ?assertEqual(<<"instance_already_exists">>, maps:get(<<"code">>, maps:get(<<"error">>, Dup))),

    %% Create with auto-generated UUID
    {200, CAuto} = http_post(HttpPort, "/rpc/v1/native/workflows/create", #{
        <<"workflow">> => <<"order-pipeline">>,
        <<"dispatch">> => false
    }),
    AutoId = maps:get(<<"id">>, maps:get(<<"result">>, CAuto)),
    ?assert(byte_size(AutoId) >= 32),

    %% 2. create_batch
    {200, BatchResp} = http_post(HttpPort, "/rpc/v1/native/workflows/create_batch", #{
        <<"workflow">> => <<"order-pipeline">>,
        <<"dispatch">> => false,
        <<"batch">> => [
            #{<<"id">> => <<"ord-101">>, <<"params">> => #{<<"orderId">> => 101}},
            #{<<"id">> => <<"ord-102">>, <<"params">> => #{<<"orderId">> => 102}}
        ]
    }),
    BatchRes = maps:get(<<"result">>, BatchResp),
    ?assertEqual(2, maps:get(<<"count">>, BatchRes)),
    ?assertEqual(2, length(maps:get(<<"instances">>, BatchRes))),

    %% create_batch duplicate rejection is atomic (ord-103 should NOT be inserted)
    {400, BatchDup} = http_post(HttpPort, "/rpc/v1/native/workflows/create_batch", #{
        <<"workflow">> => <<"order-pipeline">>,
        <<"batch">> => [
            #{<<"id">> => <<"ord-103">>},
            #{<<"id">> => <<"ord-101">>}
        ]
    }),
    ?assertEqual(<<"instance_already_exists">>, maps:get(<<"code">>, maps:get(<<"error">>, BatchDup))),
    {404, Missing103} = http_post(HttpPort, "/rpc/v1/native/workflows/get", #{
        <<"workflow">> => <<"order-pipeline">>,
        <<"id">> => <<"ord-103">>
    }),
    ?assertEqual(<<"not_found">>, maps:get(<<"code">>, maps:get(<<"error">>, Missing103))),

    %% 3. get & status
    {200, GetResp} = http_post(HttpPort, "/rpc/v1/native/workflows/get", #{
        <<"workflow">> => <<"order-pipeline">>,
        <<"id">> => <<"ord-100">>
    }),
    ?assertEqual(#{<<"orderId">> => 100, <<"amount">> => 49.95},
                 maps:get(<<"params">>, maps:get(<<"result">>, GetResp))),

    %% 4. pause -> resume -> terminate -> restart
    {200, PauseResp} = http_post(HttpPort, "/rpc/v1/native/workflows/pause", #{
        <<"workflow">> => <<"order-pipeline">>,
        <<"id">> => <<"ord-100">>
    }),
    ?assertEqual(<<"paused">>, maps:get(<<"status">>, maps:get(<<"result">>, PauseResp))),

    {200, ResumeResp} = http_post(HttpPort, "/rpc/v1/native/workflows/resume", #{
        <<"workflow">> => <<"order-pipeline">>,
        <<"id">> => <<"ord-100">>
    }),
    ?assertEqual(<<"running">>, maps:get(<<"status">>, maps:get(<<"result">>, ResumeResp))),

    {200, TermResp} = http_post(HttpPort, "/rpc/v1/native/workflows/terminate", #{
        <<"workflow">> => <<"order-pipeline">>,
        <<"id">> => <<"ord-100">>
    }),
    ?assertEqual(<<"terminated">>, maps:get(<<"status">>, maps:get(<<"result">>, TermResp))),

    %% Cannot pause terminated instance
    {400, BadPause} = http_post(HttpPort, "/rpc/v1/native/workflows/pause", #{
        <<"workflow">> => <<"order-pipeline">>,
        <<"id">> => <<"ord-100">>
    }),
    ?assertEqual(<<"invalid_state">>, maps:get(<<"code">>, maps:get(<<"error">>, BadPause))),

    %% Restart resets terminated instance and increments run_count
    {200, RestartResp} = http_post(HttpPort, "/rpc/v1/native/workflows/restart", #{
        <<"workflow">> => <<"order-pipeline">>,
        <<"id">> => <<"ord-100">>,
        <<"dispatch">> => false
    }),
    ?assertEqual(<<"queued">>, maps:get(<<"status">>, maps:get(<<"result">>, RestartResp))),
    {200, GetRestarted} = http_post(HttpPort, "/rpc/v1/native/workflows/get", #{
        <<"workflow">> => <<"order-pipeline">>,
        <<"id">> => <<"ord-100">>
    }),
    ?assertEqual(2, maps:get(<<"run_count">>, maps:get(<<"result">>, GetRestarted))),

    %% 5. list_instances & list_workflows & stats
    {200, ListInst} = http_post(HttpPort, "/rpc/v1/native/workflows/list_instances", #{
        <<"workflow">> => <<"order-pipeline">>
    }),
    ?assertEqual(4, maps:get(<<"count">>, maps:get(<<"result">>, ListInst))),

    {200, ListWf} = http_post(HttpPort, "/rpc/v1/native/workflows/list_workflows", #{}),
    [WfEntry] = maps:get(<<"workflows">>, maps:get(<<"result">>, ListWf)),
    ?assertEqual(<<"order-pipeline">>, maps:get(<<"name">>, WfEntry)),
    ?assertEqual(4, maps:get(<<"total">>, maps:get(<<"instances">>, WfEntry))),

    Stats = workerd_binding_workflows:stats(),
    ?assertEqual(4, maps:get(<<"resource_count">>, Stats)).

test_step_checkpointing_sleep_and_events(#{http_port := HttpPort}) ->
    workerd_binding_workflows:reset_state(),

    %% Create workflow instance
    {200, _} = http_post(HttpPort, "/rpc/v1/native/workflows/create", #{
        <<"workflow">> => <<"checkout-wf">>,
        <<"id">> => <<"chk-1">>,
        <<"dispatch">> => false
    }),

    %% 1. step_get miss -> step_put -> step_get hit (memoization)
    {200, Miss} = http_post(HttpPort, "/rpc/v1/native/workflows/step_get", #{
        <<"workflow">> => <<"checkout-wf">>,
        <<"id">> => <<"chk-1">>,
        <<"step">> => <<"charge-card">>
    }),
    ?assertEqual(false, maps:get(<<"found">>, maps:get(<<"result">>, Miss))),

    {200, PutRes} = http_post(HttpPort, "/rpc/v1/native/workflows/step_put", #{
        <<"workflow">> => <<"checkout-wf">>,
        <<"id">> => <<"chk-1">>,
        <<"step">> => <<"charge-card">>,
        <<"kind">> => <<"do">>,
        <<"result">> => #{<<"chargeId">> => <<"ch_999">>, <<"paid">> => true},
        <<"attempts">> => 2
    }),
    ?assertEqual(true, maps:get(<<"ok">>, maps:get(<<"result">>, PutRes))),

    {200, Hit} = http_post(HttpPort, "/rpc/v1/native/workflows/step_get", #{
        <<"workflow">> => <<"checkout-wf">>,
        <<"id">> => <<"chk-1">>,
        <<"step">> => <<"charge-card">>
    }),
    ?assertEqual(true, maps:get(<<"found">>, maps:get(<<"result">>, Hit))),
    Step1 = maps:get(<<"step">>, maps:get(<<"result">>, Hit)),
    ?assertEqual(#{<<"chargeId">> => <<"ch_999">>, <<"paid">> => true}, maps:get(<<"result">>, Step1)),
    ?assertEqual(2, maps:get(<<"attempts">>, Step1)),

    %% 2. step_sleep (120ms) -> instance enters waiting -> auto-wakes to running
    {200, SleepRes} = http_post(HttpPort, "/rpc/v1/native/workflows/step_sleep", #{
        <<"workflow">> => <<"checkout-wf">>,
        <<"id">> => <<"chk-1">>,
        <<"step">> => <<"cooldown">>,
        <<"duration">> => <<"120 ms">>
    }),
    ?assertEqual(false, maps:get(<<"completed">>, maps:get(<<"result">>, SleepRes))),
    {200, WaitingStatus} = http_post(HttpPort, "/rpc/v1/native/workflows/status", #{
        <<"workflow">> => <<"checkout-wf">>,
        <<"id">> => <<"chk-1">>
    }),
    ?assertEqual(<<"waiting">>, maps:get(<<"status">>, maps:get(<<"result">>, WaitingStatus))),

    %% Wait for Erlang timer to wake instance
    ok = wait_until(fun() ->
        {200, S} = http_post(HttpPort, "/rpc/v1/native/workflows/status", #{
            <<"workflow">> => <<"checkout-wf">>,
            <<"id">> => <<"chk-1">>
        }),
        maps:get(<<"status">>, maps:get(<<"result">>, S)) =:= <<"running">>
    end, 2000),

    %% Re-calling completed sleep step returns cached=true
    {200, SleepCached} = http_post(HttpPort, "/rpc/v1/native/workflows/step_sleep", #{
        <<"workflow">> => <<"checkout-wf">>,
        <<"id">> => <<"chk-1">>,
        <<"step">> => <<"cooldown">>,
        <<"duration">> => <<"120 ms">>
    }),
    ?assertEqual(true, maps:get(<<"completed">>, maps:get(<<"result">>, SleepCached))),
    ?assertEqual(true, maps:get(<<"cached">>, maps:get(<<"result">>, SleepCached))),

    %% 3. step_wait_for_event (waiting first) -> send_event wakes & completes step
    {200, Wait1} = http_post(HttpPort, "/rpc/v1/native/workflows/step_wait_for_event", #{
        <<"workflow">> => <<"checkout-wf">>,
        <<"id">> => <<"chk-1">>,
        <<"step">> => <<"await-approval">>,
        <<"type">> => <<"manager-approved">>
    }),
    ?assertEqual(false, maps:get(<<"found">>, maps:get(<<"result">>, Wait1))),
    ?assertEqual(<<"waiting">>, maps:get(<<"status">>, maps:get(<<"result">>, Wait1))),

    {200, SendEv1} = http_post(HttpPort, "/rpc/v1/native/workflows/send_event", #{
        <<"workflow">> => <<"checkout-wf">>,
        <<"id">> => <<"chk-1">>,
        <<"type">> => <<"manager-approved">>,
        <<"payload">> => #{<<"approver">> => <<"alice">>}
    }),
    ?assertEqual(true, maps:get(<<"woke_instance">>, maps:get(<<"result">>, SendEv1))),
    ?assertEqual(<<"running">>, maps:get(<<"status">>, maps:get(<<"result">>, SendEv1))),

    %% Subsequent waitForEvent for same step returns cached event
    {200, Wait1Cached} = http_post(HttpPort, "/rpc/v1/native/workflows/step_wait_for_event", #{
        <<"workflow">> => <<"checkout-wf">>,
        <<"id">> => <<"chk-1">>,
        <<"step">> => <<"await-approval">>,
        <<"type">> => <<"manager-approved">>
    }),
    ?assertEqual(true, maps:get(<<"found">>, maps:get(<<"result">>, Wait1Cached))),
    ?assertEqual(true, maps:get(<<"cached">>, maps:get(<<"result">>, Wait1Cached))),
    ?assertEqual(#{<<"approver">> => <<"alice">>},
                 maps:get(<<"payload">>, maps:get(<<"event">>, maps:get(<<"result">>, Wait1Cached)))),

    %% 4. send_event queued BEFORE step_wait_for_event -> consumed from mailbox immediately
    {200, SendEv2} = http_post(HttpPort, "/rpc/v1/native/workflows/send_event", #{
        <<"workflow">> => <<"checkout-wf">>,
        <<"id">> => <<"chk-1">>,
        <<"type">> => <<"shipment-packed">>,
        <<"payload">> => #{<<"tracking">> => <<"TRK-42">>}
    }),
    ?assertEqual(false, maps:get(<<"woke_instance">>, maps:get(<<"result">>, SendEv2))),

    {200, Wait2} = http_post(HttpPort, "/rpc/v1/native/workflows/step_wait_for_event", #{
        <<"workflow">> => <<"checkout-wf">>,
        <<"id">> => <<"chk-1">>,
        <<"step">> => <<"await-shipment">>,
        <<"type">> => <<"shipment-packed">>
    }),
    ?assertEqual(true, maps:get(<<"found">>, maps:get(<<"result">>, Wait2))),
    ?assertEqual(#{<<"tracking">> => <<"TRK-42">>},
                 maps:get(<<"payload">>, maps:get(<<"event">>, maps:get(<<"result">>, Wait2)))),

    %% 5. Complete workflow and verify steps journal ordering in status
    {200, DoneResp} = http_post(HttpPort, "/rpc/v1/native/workflows/complete", #{
        <<"workflow">> => <<"checkout-wf">>,
        <<"id">> => <<"chk-1">>,
        <<"output">> => #{<<"ok">> => true, <<"tracking">> => <<"TRK-42">>}
    }),
    Done = maps:get(<<"result">>, DoneResp),
    ?assertEqual(<<"complete">>, maps:get(<<"status">>, Done)),
    ?assertEqual(#{<<"ok">> => true, <<"tracking">> => <<"TRK-42">>}, maps:get(<<"output">>, Done)),
    StepNames = [maps:get(<<"name">>, S) || S <- maps:get(<<"steps">>, Done)],
    ?assertEqual([<<"charge-card">>, <<"cooldown">>, <<"await-approval">>, <<"await-shipment">>], StepNames),

    %% Restart wipes step journal and resets output
    {200, _} = http_post(HttpPort, "/rpc/v1/native/workflows/restart", #{
        <<"workflow">> => <<"checkout-wf">>,
        <<"id">> => <<"chk-1">>,
        <<"dispatch">> => false
    }),
    {200, AfterRestart} = http_post(HttpPort, "/rpc/v1/native/workflows/status", #{
        <<"workflow">> => <<"checkout-wf">>,
        <<"id">> => <<"chk-1">>
    }),
    ?assertEqual([], maps:get(<<"steps">>, maps:get(<<"result">>, AfterRestart))),
    ?assertEqual(null, maps:get(<<"output">>, maps:get(<<"result">>, AfterRestart))).

test_live_worker_dispatch(#{http_port := HttpPort}) ->
    workerd_binding_workflows:reset_state(),
    Self = self(),
    {MockPid, MockPort} = start_mock_http_server(fun(Path, _Headers, Body) ->
        {ok, Dec} = workerd_rpc_config:json_decode(Body),
        Self ! {worker_wf_called, Path, Dec},
        Resp = workerd_rpc_config:json_encode(#{
            <<"status">> => <<"complete">>,
            <<"output">> => #{<<"processed">> => true, <<"id">> => maps:get(<<"id">>, Dec)}
        }),
        {200, Resp}
    end),
    try
        SvcUrl = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        {ok, _} = workerd_rpc_registry:route_upsert(#{
            <<"worker">> => <<"billing-worker">>,
            <<"namespace">> => <<"default">>,
            <<"service_url">> => SvcUrl,
            <<"ready">> => true
        }),
        {200, _} = http_post(HttpPort, "/rpc/v1/native/workflows/create", #{
            <<"workflow">> => <<"invoice-wf">>,
            <<"class_name">> => <<"InvoiceWorkflow">>,
            <<"script_name">> => <<"billing-worker">>,
            <<"namespace">> => <<"default">>,
            <<"id">> => <<"inv-77">>,
            <<"params">> => #{<<"invoice">> => 77}
        }),
        receive
            {worker_wf_called, Path, ReqJson} ->
                ?assertEqual(<<"/__workerd_workflow">>, Path),
                ?assertEqual(<<"invoice-wf">>, maps:get(<<"workflow">>, ReqJson)),
                ?assertEqual(<<"inv-77">>, maps:get(<<"id">>, ReqJson)),
                ?assertEqual(#{<<"invoice">> => 77}, maps:get(<<"params">>, ReqJson))
        after 3000 ->
            error(worker_workflow_dispatch_timeout)
        end,
        ok = wait_until(fun() ->
            {200, S} = http_post(HttpPort, "/rpc/v1/native/workflows/status", #{
                <<"workflow">> => <<"invoice-wf">>,
                <<"id">> => <<"inv-77">>
            }),
            maps:get(<<"status">>, maps:get(<<"result">>, S)) =:= <<"complete">>
        end, 2000),
        {200, FinalStatus} = http_post(HttpPort, "/rpc/v1/native/workflows/status", #{
            <<"workflow">> => <<"invoice-wf">>,
            <<"id">> => <<"inv-77">>
        }),
        ?assertEqual(#{<<"processed">> => true, <<"id">> => <<"inv-77">>},
                     maps:get(<<"output">>, maps:get(<<"result">>, FinalStatus)))
    after
        MockPid ! stop
    end.

test_external_temporal_override(#{http_port := HttpPort}) ->
    Self = self(),
    {MockPid, MockPort} = start_mock_http_server(fun(Path, Headers, Body) ->
        {ok, Dec} = workerd_rpc_config:json_decode(Body),
        Self ! {temporal_called, Path, Headers, Dec},
        Resp = workerd_rpc_config:json_encode(#{
            <<"ok">> => true,
            <<"result">> => #{
                <<"id">> => <<"temporal-run-1">>,
                <<"status">> => <<"running">>,
                <<"engine">> => <<"temporal">>
            }
        }),
        {200, Resp}
    end),
    Endpoint = lists:flatten(io_lib:format("http://127.0.0.1:~p", [MockPort])),
    true = os:putenv("BINDING_WORKFLOWS_PROVIDER", "temporal"),
    true = os:putenv("BINDING_WORKFLOWS_ENDPOINT", Endpoint),
    true = os:putenv("BINDING_WORKFLOWS_TOKEN", "temporal-secret-token"),
    try
        {ok, Entry} = workerd_native_bindings:get_binding(<<"workflows">>),
        ?assertEqual(<<"temporal">>, maps:get(<<"downstream_provider">>, Entry)),
        ?assertEqual(false, maps:get(<<"requires_downstream">>, Entry)),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, Entry)),

        {200, CreateResp} = http_post(HttpPort, "/rpc/v1/native/workflows/create", #{
            <<"workflow">> => <<"etl-job">>,
            <<"id">> => <<"temporal-run-1">>,
            <<"params">> => #{<<"source">> => <<"s3://bucket">>}
        }),
        ?assertEqual(true, maps:get(<<"ok">>, CreateResp)),
        Res = maps:get(<<"result">>, CreateResp),
        ?assertEqual(<<"temporal-run-1">>, maps:get(<<"id">>, Res)),
        ?assertEqual(<<"temporal">>, maps:get(<<"engine">>, Res)),

        receive
            {temporal_called, Path, Headers, ReqJson} ->
                ?assertEqual(<<"/workflows/create">>, Path),
                ?assertEqual(<<"Bearer temporal-secret-token">>, maps:get(<<"authorization">>, Headers)),
                ?assertEqual(<<"temporal">>, maps:get(<<"x-workerd-workflows-provider">>, Headers)),
                ?assertEqual(<<"create">>, maps:get(<<"op">>, ReqJson)),
                ?assertEqual(<<"etl-job">>, maps:get(<<"workflow">>, ReqJson))
        after 2000 ->
            error(temporal_override_not_called)
        end
    after
        clear_env(),
        MockPid ! stop
    end.

%%%===================================================================
%%% Helpers
%%%===================================================================

clear_env() ->
    _ = os:unsetenv("BINDING_WORKFLOWS_ENABLED"),
    _ = os:unsetenv("BINDING_WORKFLOWS_PROVIDER"),
    _ = os:unsetenv("BINDING_WORKFLOWS_ENDPOINT"),
    _ = os:unsetenv("BINDING_WORKFLOWS_TOKEN"),
    _ = os:unsetenv("BINDING_WORKFLOWS_API_KEY"),
    _ = os:unsetenv("BINDINGS_CONFIG_JSON"),
    ok.

http_post(Port, Path, Payload) ->
    _ = application:ensure_all_started(inets),
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    Body = workerd_rpc_config:json_encode(Payload),
    {ok, {{_, Status, _}, _, RespBody}} =
        httpc:request(post, {Url, [], "application/json", Body}, [{timeout, 5000}], [{body_format, binary}]),
    {ok, Decoded} = workerd_rpc_config:json_decode(RespBody),
    {Status, Decoded}.

wait_until(Pred, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    wait_until_loop(Pred, Deadline).

wait_until_loop(Pred, Deadline) ->
    case Pred() of
        true -> ok;
        false ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true -> error(wait_until_timeout);
                false ->
                    timer:sleep(25),
                    wait_until_loop(Pred, Deadline)
            end
    end.

start_mock_http_server(Handler) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(Listen),
    Pid = spawn(fun() -> mock_accept_loop(Listen, Handler) end),
    {Pid, Port}.

mock_accept_loop(Listen, Handler) ->
    receive
        stop ->
            gen_tcp:close(Listen),
            ok
    after 0 ->
        case gen_tcp:accept(Listen, 100) of
            {ok, Sock} ->
                spawn(fun() -> handle_mock_conn(Sock, Handler) end),
                mock_accept_loop(Listen, Handler);
            {error, timeout} ->
                mock_accept_loop(Listen, Handler);
            {error, _} ->
                ok
        end
    end.

handle_mock_conn(Sock, Handler) ->
    try
        {Path, Headers, Body} = read_http_req(Sock, <<>>),
        {Status, RespBody} = Handler(Path, Headers, Body),
        StatusText = case Status of
            200 -> <<"OK">>;
            _ -> <<"Error">>
        end,
        Resp = iolist_to_binary([
            <<"HTTP/1.1 ">>, integer_to_binary(Status), <<" ">>, StatusText, <<"\r\n">>,
            <<"Content-Type: application/json\r\n">>,
            <<"Content-Length: ">>, integer_to_binary(byte_size(RespBody)), <<"\r\n">>,
            <<"Connection: close\r\n\r\n">>,
            RespBody
        ]),
        _ = gen_tcp:send(Sock, Resp)
    after
        gen_tcp:close(Sock)
    end.

read_http_req(Sock, Acc) ->
    case binary:split(Acc, <<"\r\n\r\n">>) of
        [Head, Rest] ->
            [ReqLine | HdrLines] = binary:split(Head, <<"\r\n">>, [global]),
            [_Method, Path | _] = binary:split(ReqLine, <<" ">>, [global]),
            Headers = parse_headers(HdrLines, #{}),
            ContentLen = workerd_rpc_config:to_integer(maps:get(<<"content-length">>, Headers, <<"0">>), 0),
            Body = read_exact_body(Sock, Rest, ContentLen),
            {Path, Headers, Body};
        [_] ->
            case gen_tcp:recv(Sock, 0, 2000) of
                {ok, Chunk} -> read_http_req(Sock, <<Acc/binary, Chunk/binary>>);
                _ -> {<<"/">>, #{}, <<>>}
            end
    end.

parse_headers([], Acc) ->
    Acc;
parse_headers([Line | Rest], Acc) ->
    case binary:split(Line, <<":">>) of
        [K, V] ->
            parse_headers(Rest, Acc#{string:lowercase(string:trim(K)) => string:trim(V)});
        _ ->
            parse_headers(Rest, Acc)
    end.

read_exact_body(_Sock, Buf, Needed) when byte_size(Buf) >= Needed ->
    binary:part(Buf, 0, Needed);
read_exact_body(Sock, Buf, Needed) ->
    case gen_tcp:recv(Sock, 0, 2000) of
        {ok, Chunk} -> read_exact_body(Sock, <<Buf/binary, Chunk/binary>>, Needed);
        _ -> Buf
    end.
