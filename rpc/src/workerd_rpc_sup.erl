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
        #{
            id => workerd_rpc_registry,
            start => {workerd_rpc_registry, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [workerd_rpc_registry]
        },
        #{
            id => workerd_rpc_tail,
            start => {workerd_rpc_tail, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [workerd_rpc_tail]
        },
        #{
            id => workerd_rpc_tcp,
            start => {workerd_rpc_tcp, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [workerd_rpc_tcp]
        },
        #{
            id => workerd_rpc_http,
            start => {workerd_rpc_http, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [workerd_rpc_http]
        }
    ],
    {ok, {SupFlags, Children}}.
