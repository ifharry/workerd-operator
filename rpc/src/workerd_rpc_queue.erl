-module(workerd_rpc_queue).
-behaviour(gen_server).

-export([
    start_link/0,
    enqueue/2,
    enqueue_batch/2,
    register_consumer/2,
    unregister_consumer/1,
    stats/1,
    dlq_list/2
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-define(CONSUMERS_TAB, workerd_rpc_queue_consumers).
-define(PENDING_TAB, workerd_rpc_queue_pending).
-define(DLQ_TAB, workerd_rpc_queue_dlq).
-define(STATS_TAB, workerd_rpc_queue_stats).
-define(DELIVERY_TICK_MS, 200).

-record(state, {
    tick_ref :: reference() | undefined
}).

%%%===================================================================
%%% Public API
%%%===================================================================

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

enqueue(Queue, Message) ->
    enqueue_batch(Queue, [Message]).

enqueue_batch(Queue, Messages) when is_list(Messages) ->
    Q = workerd_rpc_config:to_binary(Queue),
    {ok, Count} = workerd_rpc_registry:queue_enqueue_batch(Q, Messages),
    ok = gen_server:call(?MODULE, {enqueue_pending, Q, Messages}),
    {ok, Count}.

register_consumer(Queue, Spec) when is_map(Spec) ->
    gen_server:call(?MODULE, {register_consumer, workerd_rpc_config:to_binary(Queue), Spec}).

unregister_consumer(Queue) ->
    gen_server:call(?MODULE, {unregister_consumer, workerd_rpc_config:to_binary(Queue)}).

stats(Queue) ->
    Q = workerd_rpc_config:to_binary(Queue),
    PendingCount = length(ets:match_object(?PENDING_TAB, {{Q, '_'}, '_'})),
    Consumer = case ets:lookup(?CONSUMERS_TAB, Q) of
        [{_, C}] -> C;
        [] -> null
    end,
    BaseStats = case ets:lookup(?STATS_TAB, Q) of
        [{_, S}] -> S;
        [] -> #{enqueued => 0, delivered => 0, failed => 0, dlq => 0}
    end,
    #{
        <<"queue">> => Q,
        <<"pending">> => PendingCount,
        <<"enqueued">> => maps:get(enqueued, BaseStats, 0),
        <<"delivered">> => maps:get(delivered, BaseStats, 0),
        <<"failed">> => maps:get(failed, BaseStats, 0),
        <<"dlq_count">> => maps:get(dlq, BaseStats, 0),
        <<"consumer">> => Consumer
    }.

dlq_list(Queue, Limit) ->
    Q = workerd_rpc_config:to_binary(Queue),
    Lim = max(1, workerd_rpc_config:to_integer(Limit, 100)),
    Items = ets:match_object(?DLQ_TAB, {{Q, '_'}, '_'}),
    Sorted = lists:sort(fun({{_, S1}, _}, {{_, S2}, _}) -> S1 =< S2 end, Items),
    Msgs = [M || {_, M} <- Sorted],
    case length(Msgs) > Lim of
        true -> lists:nthtail(length(Msgs) - Lim, Msgs);
        false -> Msgs
    end.

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init([]) ->
    ets:new(?CONSUMERS_TAB, [named_table, set, protected, {read_concurrency, true}]),
    ets:new(?PENDING_TAB, [named_table, ordered_set, protected, {read_concurrency, true}]),
    ets:new(?DLQ_TAB, [named_table, ordered_set, protected, {read_concurrency, true}]),
    ets:new(?STATS_TAB, [named_table, set, protected, {read_concurrency, true}]),
    Ref = erlang:send_after(?DELIVERY_TICK_MS, self(), deliver_tick),
    {ok, #state{tick_ref = Ref}}.

handle_call({enqueue_pending, Queue, Messages}, _From, State) ->
    Now = erlang:system_time(millisecond),
    lists:foreach(
        fun(Msg) ->
            Seq = erlang:unique_integer([monotonic, positive]),
            DelaySecs = case Msg of
                M when is_map(M) -> max(0, workerd_rpc_config:to_integer(maps:get(<<"delay_secs">>, M, 0), 0));
                _ -> 0
            end,
            Entry = #{
                <<"id">> => integer_to_binary(Seq),
                <<"timestamp_ms">> => Now,
                <<"body">> => Msg,
                <<"attempts">> => 0,
                <<"next_attempt_ms">> => Now + (DelaySecs * 1000)
            },
            ets:insert(?PENDING_TAB, {{Queue, Seq}, Entry}),
            maybe_mirror_queue_redis(Queue, Entry)
        end,
        Messages
    ),
    bump_stat(Queue, enqueued, length(Messages)),
    {reply, ok, State};

handle_call({register_consumer, Queue, Spec}, _From, State) ->
    Consumer = #{
        <<"queue">> => Queue,
        <<"worker">> => workerd_rpc_config:to_binary(maps:get(<<"worker">>, Spec, <<>>)),
        <<"target_url">> => workerd_rpc_config:to_binary(maps:get(<<"target_url">>, Spec, <<>>)),
        <<"max_batch_size">> => max(1, workerd_rpc_config:to_integer(maps:get(<<"max_batch_size">>, Spec, 10), 10)),
        <<"max_retries">> => max(1, workerd_rpc_config:to_integer(maps:get(<<"max_retries">>, Spec, 3), 3)),
        <<"dead_letter_queue">> => workerd_rpc_config:to_binary(
            maps:get(<<"dead_letter_queue">>, Spec, <<Queue/binary, "-dlq">>)
        )
    },
    ets:insert(?CONSUMERS_TAB, {Queue, Consumer}),
    {reply, {ok, Consumer}, State};

handle_call({unregister_consumer, Queue}, _From, State) ->
    ets:delete(?CONSUMERS_TAB, Queue),
    {reply, ok, State};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast({delivery_result, Queue, BatchEntries, ok}, State) ->
    bump_stat(Queue, delivered, length(BatchEntries)),
    {noreply, State};

handle_cast({delivery_result, Queue, BatchEntries, {error, Reason}}, State) ->
    Now = erlang:system_time(millisecond),
    {MaxRetries, DlqName} = case ets:lookup(?CONSUMERS_TAB, Queue) of
        [{_, #{<<"max_retries">> := MR, <<"dead_letter_queue">> := DLQ}}] -> {MR, DLQ};
        [] -> {3, <<Queue/binary, "-dlq">>}
    end,
    lists:foreach(
        fun(Entry) ->
            Attempts = maps:get(<<"attempts">>, Entry, 0) + 1,
            case Attempts >= MaxRetries of
                true ->
                    Seq = erlang:unique_integer([monotonic, positive]),
                    DlqRec = Entry#{
                        <<"attempts">> => Attempts,
                        <<"failed_at_ms">> => Now,
                        <<"error">> => workerd_rpc_config:to_binary(Reason),
                        <<"dead_letter_queue">> => DlqName
                    },
                    ets:insert(?DLQ_TAB, {{Queue, Seq}, DlqRec}),
                    bump_stat(Queue, failed, 1),
                    bump_stat(Queue, dlq, 1);
                false ->
                    Seq = erlang:unique_integer([monotonic, positive]),
                    RetryEntry = Entry#{
                        <<"attempts">> => Attempts,
                        <<"next_attempt_ms">> => Now + 150
                    },
                    ets:insert(?PENDING_TAB, {{Queue, Seq}, RetryEntry}),
                    bump_stat(Queue, failed, 1)
            end
        end,
        BatchEntries
    ),
    {noreply, State};

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(deliver_tick, State) ->
    Ref = erlang:send_after(?DELIVERY_TICK_MS, self(), deliver_tick),
    case workerd_rpc_leader:is_local_leader() of
        true ->
            dispatch_due_batches();
        false ->
            ok
    end,
    {noreply, State#state{tick_ref = Ref}};

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

%%%===================================================================
%%% Batch Delivery (Leader-Only)
%%%===================================================================

dispatch_due_batches() ->
    Now = erlang:system_time(millisecond),
    Consumers = ets:tab2list(?CONSUMERS_TAB),
    Self = self(),
    lists:foreach(
        fun({Queue, Consumer}) ->
            MaxBatch = maps:get(<<"max_batch_size">>, Consumer, 10),
            Due = [
                {Key, Entry}
                || {Key, Entry} <- ets:match_object(?PENDING_TAB, {{Queue, '_'}, '_'}),
                maps:get(<<"next_attempt_ms">>, Entry, 0) =< Now
            ],
            Sorted = lists:sort(fun({{_, S1}, _}, {{_, S2}, _}) -> S1 =< S2 end, Due),
            Batch = lists:sublist(Sorted, MaxBatch),
            case Batch of
                [] ->
                    ok;
                _ ->
                    lists:foreach(fun({K, _}) -> ets:delete(?PENDING_TAB, K) end, Batch),
                    Entries = [E || {_, E} <- Batch],
                    spawn(fun() ->
                        Res = deliver_batch_http(Queue, Consumer, Entries),
                        gen_server:cast(Self, {delivery_result, Queue, Entries, Res})
                    end)
            end
        end,
        Consumers
    ).

deliver_batch_http(Queue, Consumer, Entries) ->
    case resolve_consumer_url(Consumer) of
        <<>> ->
            {error, no_consumer_target};
        TargetUrl ->
            Payload = workerd_rpc_config:json_encode(#{
                <<"queue">> => Queue,
                <<"messages">> => Entries
            }),
            Headers = [
                {"content-type", "application/json"},
                {"x-workerd-queue-batch", "true"},
                {"x-queue-name", binary_to_list(Queue)}
            ],
            case httpc:request(post, {binary_to_list(TargetUrl), Headers, "application/json", Payload}, [{timeout, 5000}], [{body_format, binary}]) of
                {ok, {{_, Status, _}, _, _}} when Status >= 200, Status < 300 ->
                    ok;
                {ok, {{_, Status, _}, _, Body}} ->
                    {error, {http_status, Status, Body}};
                {error, Reason} ->
                    {error, Reason}
            end
    end.

resolve_consumer_url(#{<<"target_url">> := Url}) when Url =/= <<>> ->
    Url;
resolve_consumer_url(#{<<"worker">> := Worker}) when Worker =/= <<>> ->
    case workerd_rpc_registry:route_resolve(Worker) of
        {ok, Route} ->
            Base = string:trim(maps:get(<<"service_url">>, Route, <<>>), trailing, "/"),
            case Base of
                <<>> -> <<>>;
                _ -> <<Base/binary, "/__workerd_queue">>
            end;
        _ ->
            <<>>
    end;
resolve_consumer_url(_) ->
    <<>>.

bump_stat(Queue, Field, Delta) ->
    Cur = case ets:lookup(?STATS_TAB, Queue) of
        [{_, S}] -> S;
        [] -> #{enqueued => 0, delivered => 0, failed => 0, dlq => 0}
    end,
    ets:insert(?STATS_TAB, {Queue, Cur#{Field => maps:get(Field, Cur, 0) + Delta}}).

maybe_mirror_queue_redis(Queue, Entry) ->
    case workerd_rpc_config:queue_backend() of
        <<"redis">> ->
            case workerd_rpc_config:kv_redis_url() of
                <<>> -> ok;
                Url ->
                    RKey = <<"workerd:queue:", Queue/binary>>,
                    _ = workerd_rpc_provider_redis:exec_command(Url, [<<"RPUSH">>, RKey, workerd_rpc_config:json_encode(Entry)]),
                    ok
            end;
        _ ->
            ok
    end.
