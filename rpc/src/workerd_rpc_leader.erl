-module(workerd_rpc_leader).
-behaviour(gen_server).

-export([
    start_link/0,
    status/0,
    is_local_leader/0,
    is_global_leader/0,
    local_leader/0,
    global_leader_pop/0,
    handle_heartbeat/1,
    handle_election/1,
    step_down/0,
    trigger_election/0,
    peers_updated/0
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-define(PG_SCOPE, workerd_rpc_pg).
-define(LEADERS_GROUP, pop_leaders).
-define(LOCAL_LEADER_KEY, {workerd_rpc_leader, is_local_leader}).

-record(state, {
    pg_mon :: reference(),
    tick_ref :: reference() | undefined,
    election_in_flight :: boolean(),
    %% Tier 1: Intra-POP Erlang Leader Election
    local_leader :: node(),
    is_local_leader :: boolean(),
    local_term :: non_neg_integer(),
    %% Tier 2: Inter-POP Global Leader Election
    global_leader_pop :: binary(),
    is_global_leader :: boolean(),
    global_term :: non_neg_integer(),
    global_priority :: integer(),
    lease_expires_at_ms :: integer(),
    last_heartbeat_ms :: integer(),
    voted_for :: binary() | undefined,
    voted_term :: non_neg_integer(),
    step_down_until_ms :: integer()
}).

%%%===================================================================
%%% Public API
%%%===================================================================

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

status() ->
    gen_server:call(?MODULE, status).

is_local_leader() ->
    persistent_term:get(?LOCAL_LEADER_KEY, true).

is_global_leader() ->
    maps:get(<<"is_global_leader">>, status(), false).

local_leader() ->
    maps:get(<<"local_leader">>, status(), workerd_rpc_config:node_bin()).

global_leader_pop() ->
    maps:get(<<"global_leader_pop">>, status(), workerd_rpc_config:pop_id()).

handle_heartbeat(Req) when is_map(Req) ->
    gen_server:call(?MODULE, {heartbeat, Req}).

handle_election(Req) when is_map(Req) ->
    gen_server:call(?MODULE, {election, Req}).

step_down() ->
    gen_server:call(?MODULE, step_down).

trigger_election() ->
    gen_server:cast(?MODULE, trigger_election).

peers_updated() ->
    gen_server:cast(?MODULE, peers_updated).

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init([]) ->
    ok = pg:join(?PG_SCOPE, ?LEADERS_GROUP, self()),
    {PgMon, Members} = pg:monitor(?PG_SCOPE, ?LEADERS_GROUP),
    ok = net_kernel:monitor_nodes(true),

    LocalLeader = pick_local_leader(Members),
    IsLocal = LocalLeader =:= node(),
    persistent_term:put(?LOCAL_LEADER_KEY, IsLocal),

    PopId = workerd_rpc_config:pop_id(),
    Prio = workerd_rpc_config:pop_priority(),
    Now = erlang:system_time(millisecond),
    Peers = workerd_rpc_config:federation_peers(),
    LeaseTtl = workerd_rpc_config:federation_lease_ttl_ms(),

    {GlobalLeader, IsGlobal, GlobalTerm, LeaseExp} = case Peers of
        [] ->
            {PopId, true, 1, Now + LeaseTtl};
        _ ->
            %% Wait briefly for an existing Global Leader's heartbeat before starting election
            {<<>>, false, 0, Now + min(LeaseTtl, 1000)}
    end,

    TickRef = schedule_tick(),
    {ok, #state{
        pg_mon = PgMon,
        tick_ref = TickRef,
        election_in_flight = false,
        local_leader = LocalLeader,
        is_local_leader = IsLocal,
        local_term = 1,
        global_leader_pop = GlobalLeader,
        is_global_leader = IsGlobal,
        global_term = GlobalTerm,
        global_priority = Prio,
        lease_expires_at_ms = LeaseExp,
        last_heartbeat_ms = Now,
        voted_for = undefined,
        voted_term = 0,
        step_down_until_ms = 0
    }}.

handle_call(status, _From, State) ->
    {reply, format_status(State), State};

handle_call({heartbeat, Req}, _From, State) ->
    Now = erlang:system_time(millisecond),
    LeaderPop = workerd_rpc_config:to_binary(maps:get(<<"leader_pop">>, Req, <<>>)),
    ReqTerm = workerd_rpc_config:to_integer(maps:get(<<"term">>, Req, 0), 0),
    ReqPrio = workerd_rpc_config:to_integer(maps:get(<<"priority">>, Req, 0), 0),
    LeaseTtl = max(500, workerd_rpc_config:to_integer(
        maps:get(<<"lease_ttl_ms">>, Req, current_lease_ttl_ms()),
        current_lease_ttl_ms()
    )),
    MyPop = current_pop_id(),
    MyPrio = current_pop_priority(),
    #state{global_term = CurTerm, global_leader_pop = CurLeader} = State,

    Accept = if
        LeaderPop =:= <<>> ->
            false;
        ReqTerm > CurTerm ->
            true;
        ReqTerm =:= CurTerm andalso (CurLeader =:= <<>> orelse CurLeader =:= LeaderPop) ->
            true;
        ReqTerm =:= CurTerm ->
            higher_rank(ReqPrio, LeaderPop, MyPrio, MyPop);
        true ->
            false
    end,
    case Accept of
        true ->
            Jitter = rand:uniform(max(100, min(500, LeaseTtl div 10))),
            NewState = State#state{
                global_leader_pop = LeaderPop,
                is_global_leader = (LeaderPop =:= MyPop),
                global_term = ReqTerm,
                global_priority = ReqPrio,
                lease_expires_at_ms = Now + LeaseTtl + Jitter,
                last_heartbeat_ms = Now,
                voted_for = LeaderPop,
                voted_term = ReqTerm
            },
            replicate_global_state_intra_pop(NewState),
            {reply, #{
                <<"accepted">> => true,
                <<"term">> => ReqTerm,
                <<"pop_id">> => MyPop,
                <<"server_time_ms">> => Now
            }, NewState};
        false ->
            {reply, #{
                <<"accepted">> => false,
                <<"term">> => CurTerm,
                <<"leader_pop">> => CurLeader,
                <<"pop_id">> => MyPop,
                <<"server_time_ms">> => Now
            }, State}
    end;

handle_call({election, Req}, _From, State) ->
    Now = erlang:system_time(millisecond),
    CandPop = workerd_rpc_config:to_binary(maps:get(<<"candidate_pop">>, Req, <<>>)),
    ReqTerm = workerd_rpc_config:to_integer(maps:get(<<"term">>, Req, 0), 0),
    CandPrio = workerd_rpc_config:to_integer(maps:get(<<"priority">>, Req, 0), 0),
    MyPop = current_pop_id(),
    MyPrio = current_pop_priority(),
    #state{
        global_term = CurTerm,
        voted_for = VotedFor,
        voted_term = VotedTerm,
        is_global_leader = IsGlobal,
        step_down_until_ms = StepDownUntil
    } = State,

    SteppedDown = Now < StepDownUntil,
    StrictlyHigher = CandPop =/= MyPop andalso higher_rank(CandPrio, CandPop, MyPrio, MyPop),
    CanVote = if
        CandPop =:= <<>> ->
            false;
        ReqTerm > CurTerm ->
            %% Grant if candidate has higher/equal rank OR we stepped down OR we're not leader
            SteppedDown orelse (not IsGlobal) orelse higher_rank(CandPrio, CandPop, MyPrio, MyPop);
        ReqTerm =:= CurTerm ->
            ((VotedTerm < ReqTerm orelse VotedFor =:= undefined orelse VotedFor =:= CandPop)
             andalso (SteppedDown orelse higher_rank(CandPrio, CandPop, MyPrio, MyPop)))
            orelse ((not IsGlobal) andalso VotedFor =:= MyPop andalso StrictlyHigher);
        true ->
            false
    end,
    case CanVote of
        true ->
            LeaseTtl = current_lease_ttl_ms(),
            NewState = State#state{
                global_term = max(CurTerm, ReqTerm),
                is_global_leader = false,
                voted_for = CandPop,
                voted_term = ReqTerm,
                lease_expires_at_ms = Now + LeaseTtl
            },
            {reply, #{
                <<"term">> => NewState#state.global_term,
                <<"vote_granted">> => true,
                <<"voter_pop">> => MyPop,
                <<"server_time_ms">> => Now
            }, NewState};
        false ->
            {reply, #{
                <<"term">> => CurTerm,
                <<"vote_granted">> => false,
                <<"voter_pop">> => MyPop,
                <<"server_time_ms">> => Now
            }, State}
    end;

handle_call(step_down, _From, State) ->
    Now = erlang:system_time(millisecond),
    LeaseTtl = current_lease_ttl_ms(),
    Peers = current_peers(),
    NewState = State#state{
        is_global_leader = false,
        global_leader_pop = <<>>,
        lease_expires_at_ms = Now,
        step_down_until_ms = Now + LeaseTtl
    },
    replicate_global_state_intra_pop(NewState),
    %% Hint peers to run an election right away
    case Peers of
        [] ->
            ok;
        _ ->
            spawn(fun() ->
                %% Notify peers via a low-priority election probe or let them see lease expired
                %% Triggering a 0-lease heartbeat lets followers immediately campaign cleanly
                Body = #{
                    <<"leader_pop">> => current_pop_id(),
                    <<"term">> => NewState#state.global_term,
                    <<"priority">> => -1,
                    <<"region">> => current_pop_region(),
                    <<"lease_ttl_ms">> => 1,
                    <<"timestamp_ms">> => Now
                },
                lists:foreach(
                    fun(Peer) ->
                        _ = workerd_rpc_federation:post_peer(Peer, <<"/rpc/v1/federation/heartbeat">>, Body)
                    end,
                    Peers
                )
            end)
    end,
    {reply, #{
        <<"stepped_down">> => true,
        <<"pop_id">> => current_pop_id(),
        <<"term">> => NewState#state.global_term
    }, NewState};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(trigger_election, State) ->
    NewState = maybe_start_election(State),
    {noreply, NewState};

handle_cast(peers_updated, State) ->
    Peers = current_peers(),
    Now = erlang:system_time(millisecond),
    NewState = case Peers of
        [] ->
            MyPop = current_pop_id(),
            State#state{
                global_leader_pop = MyPop,
                is_global_leader = true,
                global_term = max(1, State#state.global_term),
                lease_expires_at_ms = Now + current_lease_ttl_ms()
            };
        _ ->
            %% Allow prompt election if no global leader yet
            case State#state.global_leader_pop of
                <<>> -> State#state{lease_expires_at_ms = Now};
                _ -> State
            end
    end,
    {noreply, NewState};

handle_cast({intra_pop_global_state, LeaderPop, Term, Prio, LeaseExp}, State) ->
    case Term >= State#state.global_term of
        true ->
            MyPop = current_pop_id(),
            {noreply, State#state{
                global_leader_pop = LeaderPop,
                is_global_leader = (LeaderPop =:= MyPop),
                global_term = Term,
                global_priority = Prio,
                lease_expires_at_ms = LeaseExp
            }};
        false ->
            {noreply, State}
    end;

handle_cast({election_result, ElectionTerm, Outcome}, #state{global_term = CurTerm} = State) ->
    Now = erlang:system_time(millisecond),
    MyPop = current_pop_id(),
    MyPrio = current_pop_priority(),
    LeaseTtl = current_lease_ttl_ms(),
    State1 = State#state{election_in_flight = false},
    case Outcome of
        {won, _Votes} when ElectionTerm >= CurTerm ->
            WonState = State1#state{
                global_leader_pop = MyPop,
                is_global_leader = true,
                global_term = ElectionTerm,
                global_priority = MyPrio,
                lease_expires_at_ms = Now + LeaseTtl,
                last_heartbeat_ms = Now,
                voted_for = MyPop,
                voted_term = ElectionTerm
            },
            replicate_global_state_intra_pop(WonState),
            send_heartbeats_async(WonState),
            {noreply, WonState};
        {higher_term, HigherTerm} when HigherTerm > CurTerm ->
            {noreply, State1#state{
                global_term = HigherTerm,
                is_global_leader = false,
                voted_for = undefined,
                lease_expires_at_ms = Now + LeaseTtl + rand:uniform(max(100, min(500, LeaseTtl div 10)))
            }};
        {lost, _} ->
            %% Short randomized Raft split-vote backoff instead of waiting full LeaseTtl
            Backoff = 150 + rand:uniform(max(150, min(600, LeaseTtl div 4))),
            {noreply, State1#state{lease_expires_at_ms = Now + Backoff}};
        _ ->
            {noreply, State1}
    end;

handle_cast({heartbeat_rejected, HigherTerm, HigherLeader}, #state{global_term = CurTerm} = State) ->
    case HigherTerm > CurTerm of
        true ->
            Now = erlang:system_time(millisecond),
            {noreply, State#state{
                global_term = HigherTerm,
                global_leader_pop = HigherLeader,
                is_global_leader = (HigherLeader =:= current_pop_id()),
                lease_expires_at_ms = Now + current_lease_ttl_ms()
            }};
        false ->
            {noreply, State}
    end;

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({PgMon, join, ?LEADERS_GROUP, _Pids}, #state{pg_mon = PgMon} = State) ->
    {noreply, recompute_local_leader(State)};

handle_info({PgMon, leave, ?LEADERS_GROUP, _Pids}, #state{pg_mon = PgMon} = State) ->
    {noreply, recompute_local_leader(State)};

handle_info({nodeup, _Node}, State) ->
    {noreply, recompute_local_leader(State)};

handle_info({nodedown, _Node}, State) ->
    {noreply, recompute_local_leader(State)};

handle_info(tick, State) ->
    TickRef = schedule_tick(),
    State1 = State#state{tick_ref = TickRef},
    State2 = handle_global_tick(State1),
    {noreply, State2};

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, #state{pg_mon = PgMon}) ->
    try pg:demonitor(?PG_SCOPE, PgMon) catch _:_ -> ok end,
    try pg:leave(?PG_SCOPE, ?LEADERS_GROUP, self()) catch _:_ -> ok end,
    ok.

%%%===================================================================
%%% Tier 1: Intra-POP Leader Election
%%%===================================================================

recompute_local_leader(#state{local_leader = OldLeader, local_term = Term} = State) ->
    Members = try pg:get_members(?PG_SCOPE, ?LEADERS_GROUP) catch _:_ -> [self()] end,
    NewLeader = pick_local_leader(Members),
    IsLocal = NewLeader =:= node(),
    persistent_term:put(?LOCAL_LEADER_KEY, IsLocal),
    NewTerm = case NewLeader =:= OldLeader of
        true -> Term;
        false -> Term + 1
    end,
    State#state{
        local_leader = NewLeader,
        is_local_leader = IsLocal,
        local_term = NewTerm
    }.

pick_local_leader([]) ->
    node();
pick_local_leader(Pids) ->
    Nodes = lists:usort([node(Pid) || Pid <- Pids]),
    hd(Nodes).

%%%===================================================================
%%% Tier 2: Inter-POP Global Leader Election
%%%===================================================================

handle_global_tick(#state{is_local_leader = false} = State) ->
    State;
handle_global_tick(State) ->
    Now = erlang:system_time(millisecond),
    Peers = current_peers(),
    LeaseTtl = current_lease_ttl_ms(),
    MyPop = current_pop_id(),
    case Peers of
        [] ->
            State#state{
                global_leader_pop = MyPop,
                is_global_leader = true,
                global_term = max(1, State#state.global_term),
                lease_expires_at_ms = Now + LeaseTtl
            };
        _ ->
            case State#state.is_global_leader of
                true ->
                    SyncMs = current_sync_interval_ms(),
                    case Now - State#state.last_heartbeat_ms >= SyncMs of
                        true ->
                            Updated = State#state{
                                last_heartbeat_ms = Now,
                                lease_expires_at_ms = Now + LeaseTtl
                            },
                            send_heartbeats_async(Updated),
                            Updated;
                        false ->
                            State
                    end;
                false ->
                    case Now >= State#state.lease_expires_at_ms andalso Now >= State#state.step_down_until_ms of
                        true ->
                            maybe_start_election(State);
                        false ->
                            State
                    end
            end
    end.

maybe_start_election(#state{election_in_flight = true} = State) ->
    State;
maybe_start_election(#state{is_local_leader = false} = State) ->
    State;
maybe_start_election(State) ->
    Peers = current_peers(),
    MyPop = current_pop_id(),
    MyPrio = current_pop_priority(),
    MyRegion = current_pop_region(),
    NewTerm = State#state.global_term + 1,
    LeaseTtl = current_lease_ttl_ms(),
    Now = erlang:system_time(millisecond),
    case Peers of
        [] ->
            State#state{
                global_leader_pop = MyPop,
                is_global_leader = true,
                global_term = NewTerm,
                global_priority = MyPrio,
                lease_expires_at_ms = Now + LeaseTtl,
                voted_for = MyPop,
                voted_term = NewTerm
            };
        _ ->
            Self = self(),
            ReqBody = #{
                <<"candidate_pop">> => MyPop,
                <<"term">> => NewTerm,
                <<"priority">> => MyPrio,
                <<"region">> => MyRegion,
                <<"endpoint">> => current_pop_public_url()
            },
            TotalPops = length(Peers) + 1,
            spawn(fun() ->
                Results = parallel_post_peers(Peers, <<"/rpc/v1/federation/election">>, ReqBody, 3000),
                Outcome = tally_election(Results, TotalPops, NewTerm),
                gen_server:cast(Self, {election_result, NewTerm, Outcome})
            end),
            State#state{
                election_in_flight = true,
                global_term = NewTerm,
                voted_for = MyPop,
                voted_term = NewTerm,
                lease_expires_at_ms = Now + LeaseTtl + rand:uniform(max(100, min(500, LeaseTtl div 10)))
            }
    end.

tally_election(Results, TotalPops, ElectionTerm) ->
    {Granted, Denied, Unreachable, MaxTerm} = lists:foldl(
        fun
            ({ok, Resp}, {G, D, U, MT}) when is_map(Resp) ->
                PeerTerm = workerd_rpc_config:to_integer(maps:get(<<"term">>, Resp, 0), 0),
                MT1 = max(MT, PeerTerm),
                case maps:get(<<"vote_granted">>, Resp, false) of
                    true -> {G + 1, D, U, MT1};
                    false -> {G, D + 1, U, MT1}
                end;
            ({error, _}, {G, D, U, MT}) ->
                {G, D, U + 1, MT}
        end,
        {1, 0, 0, ElectionTerm}, %% 1 vote for self
        Results
    ),
    Quorum = (TotalPops div 2) + 1,
    if
        MaxTerm > ElectionTerm ->
            {higher_term, MaxTerm};
        Granted >= Quorum ->
            {won, Granted};
        %% 2-POP graceful failover: if the sole peer is unreachable after lease expiry and did not deny
        TotalPops =:= 2 andalso Denied =:= 0 andalso Unreachable =:= 1 ->
            {won, Granted};
        true ->
            {lost, Granted}
    end.

send_heartbeats_async(State) ->
    Peers = current_peers(),
    case Peers of
        [] ->
            ok;
        _ ->
            Self = self(),
            Now = erlang:system_time(millisecond),
            Body = #{
                <<"leader_pop">> => current_pop_id(),
                <<"term">> => State#state.global_term,
                <<"priority">> => current_pop_priority(),
                <<"region">> => current_pop_region(),
                <<"lease_ttl_ms">> => current_lease_ttl_ms(),
                <<"timestamp_ms">> => Now
            },
            spawn(fun() ->
                lists:foreach(
                    fun(Peer) ->
                        spawn(fun() ->
                            case workerd_rpc_federation:post_peer(Peer, <<"/rpc/v1/federation/heartbeat">>, Body) of
                                {ok, #{<<"accepted">> := false} = Resp} ->
                                    PeerTerm = workerd_rpc_config:to_integer(maps:get(<<"term">>, Resp, 0), 0),
                                    PeerLeader = workerd_rpc_config:to_binary(maps:get(<<"leader_pop">>, Resp, <<>>)),
                                    gen_server:cast(Self, {heartbeat_rejected, PeerTerm, PeerLeader});
                                _ ->
                                    ok
                            end
                        end)
                    end,
                    Peers
                )
            end)
    end.

parallel_post_peers(Peers, Path, Body, TimeoutMs) ->
    Parent = self(),
    Ref = make_ref(),
    lists:foreach(
        fun(Peer) ->
            spawn(fun() ->
                Res = workerd_rpc_federation:post_peer(Peer, Path, Body),
                Parent ! {Ref, Res}
            end)
        end,
        Peers
    ),
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    collect_peer_results(Ref, length(Peers), Deadline, []).

collect_peer_results(_Ref, 0, _Deadline, Acc) ->
    Acc;
collect_peer_results(Ref, Remaining, Deadline, Acc) ->
    Wait = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Ref, Res} ->
            collect_peer_results(Ref, Remaining - 1, Deadline, [Res | Acc])
    after Wait ->
        Acc ++ lists:duplicate(Remaining, {error, timeout})
    end.

replicate_global_state_intra_pop(State) ->
    Members = try pg:get_members(?PG_SCOPE, ?LEADERS_GROUP) catch _:_ -> [] end,
    lists:foreach(
        fun(Pid) when Pid =/= self() ->
            gen_server:cast(Pid, {
                intra_pop_global_state,
                State#state.global_leader_pop,
                State#state.global_term,
                State#state.global_priority,
                State#state.lease_expires_at_ms
            });
           (_) -> ok
        end,
        Members
    ).

higher_rank(PrioA, PopA, PrioB, PopB) ->
    if
        PrioA > PrioB -> true;
        PrioA < PrioB -> false;
        true -> PopA =< PopB
    end.

schedule_tick() ->
    Interval = max(100, min(500, current_sync_interval_ms() div 2)),
    erlang:send_after(Interval, self(), tick).

format_status(State) ->
    #{
        <<"local_leader">> => atom_to_binary(State#state.local_leader, utf8),
        <<"is_local_leader">> => State#state.is_local_leader,
        <<"local_term">> => State#state.local_term,
        <<"global_leader_pop">> => State#state.global_leader_pop,
        <<"is_global_leader">> => State#state.is_global_leader,
        <<"global_term">> => State#state.global_term,
        <<"lease_expires_at_ms">> => State#state.lease_expires_at_ms
    }.

current_pop_id() ->
    case whereis(workerd_rpc_federation) of
        undefined -> workerd_rpc_config:pop_id();
        _ -> maps:get(<<"pop_id">>, workerd_rpc_federation:pop_info(), workerd_rpc_config:pop_id())
    end.

current_pop_region() ->
    case whereis(workerd_rpc_federation) of
        undefined -> workerd_rpc_config:pop_region();
        _ -> maps:get(<<"region">>, workerd_rpc_federation:pop_info(), workerd_rpc_config:pop_region())
    end.

current_pop_priority() ->
    case whereis(workerd_rpc_federation) of
        undefined -> workerd_rpc_config:pop_priority();
        _ -> maps:get(<<"priority">>, workerd_rpc_federation:pop_info(), workerd_rpc_config:pop_priority())
    end.

current_pop_public_url() ->
    case whereis(workerd_rpc_federation) of
        undefined -> workerd_rpc_config:pop_public_url();
        _ -> maps:get(<<"public_url">>, workerd_rpc_federation:pop_info(), workerd_rpc_config:pop_public_url())
    end.

current_peers() ->
    case whereis(workerd_rpc_federation) of
        undefined -> workerd_rpc_config:federation_peers();
        _ -> workerd_rpc_federation:peers()
    end.

current_sync_interval_ms() ->
    case whereis(workerd_rpc_federation) of
        undefined -> workerd_rpc_config:federation_sync_interval_ms();
        _ -> maps:get(<<"sync_interval_ms">>, workerd_rpc_federation:pop_info(), workerd_rpc_config:federation_sync_interval_ms())
    end.

current_lease_ttl_ms() ->
    case whereis(workerd_rpc_federation) of
        undefined -> workerd_rpc_config:federation_lease_ttl_ms();
        _ -> maps:get(<<"lease_ttl_ms">>, workerd_rpc_federation:pop_info(), workerd_rpc_config:federation_lease_ttl_ms())
    end.
