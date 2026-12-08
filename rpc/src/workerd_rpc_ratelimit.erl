-module(workerd_rpc_ratelimit).
-behaviour(gen_server).

-export([
    start_link/0,
    check/4
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-define(RL_TAB, workerd_rpc_ratelimit_win).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

check(Namespace, Key, Limit, PeriodSec) ->
    gen_server:call(?MODULE, {
        check,
        workerd_rpc_config:to_binary(Namespace),
        workerd_rpc_config:to_binary(Key),
        max(1, workerd_rpc_config:to_integer(Limit, 60)),
        max(1, workerd_rpc_config:to_integer(PeriodSec, 60))
    }).

init([]) ->
    ets:new(?RL_TAB, [named_table, set, protected, {read_concurrency, true}]),
    {ok, #{}}.

handle_call({check, Ns, Key, Limit, PeriodSec}, _From, State) ->
    Now = erlang:system_time(millisecond),
    PeriodMs = PeriodSec * 1000,
    Cutoff = Now - PeriodMs,
    Existing = case ets:lookup(?RL_TAB, {Ns, Key}) of
        [{_, Timestamps}] -> [Ts || Ts <- Timestamps, Ts > Cutoff];
        [] -> []
    end,
    case length(Existing) < Limit of
        true ->
            Updated = Existing ++ [Now],
            ets:insert(?RL_TAB, {{Ns, Key}, Updated}),
            Oldest = hd(Updated),
            {reply, {ok, #{
                <<"success">> => true,
                <<"remaining">> => Limit - length(Updated),
                <<"limit">> => Limit,
                <<"period">> => PeriodSec,
                <<"reset_at_ms">> => Oldest + PeriodMs
            }}, State};
        false ->
            ets:insert(?RL_TAB, {{Ns, Key}, Existing}),
            Oldest = hd(Existing),
            {reply, {ok, #{
                <<"success">> => false,
                <<"remaining">> => 0,
                <<"limit">> => Limit,
                <<"period">> => PeriodSec,
                <<"reset_at_ms">> => Oldest + PeriodMs
            }}, State}
    end;

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.
