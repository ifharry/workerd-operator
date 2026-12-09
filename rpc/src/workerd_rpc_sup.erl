-module(workerd_rpc_sup).
-behaviour(supervisor).

-export([start_link/0]).
-export([init/1]).

-define(PG_SCOPE, workerd_rpc_pg).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    SupFlags = #{
        strategy => rest_for_one,
        intensity => 10,
        period => 10
    },
    Children = [
        #{
            id => ?PG_SCOPE,
            start => {pg, start_link, [?PG_SCOPE]},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [pg]
        },
        worker_spec(workerd_rpc_registry),
        worker_spec(workerd_rpc_tail),
        worker_spec(workerd_rpc_leader),
        worker_spec(workerd_rpc_federation),
        worker_spec(workerd_rpc_do),
        worker_spec(workerd_rpc_r2),
        worker_spec(workerd_rpc_d1),
        worker_spec(workerd_rpc_queue),
        worker_spec(workerd_rpc_analytics),
        worker_spec(workerd_rpc_ratelimit),
        worker_spec(workerd_rpc_hyperdrive),
        worker_spec(workerd_rpc_cron),
        worker_spec(workerd_native_bindings),
        worker_spec(workerd_rpc_autoscaler),
        worker_spec(workerd_rpc_tcp),
        worker_spec(workerd_rpc_http)
    ],
    {ok, {SupFlags, Children}}.

worker_spec(Mod) ->
    #{
        id => Mod,
        start => {Mod, start_link, []},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [Mod]
    }.
