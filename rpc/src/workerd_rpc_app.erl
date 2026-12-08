-module(workerd_rpc_app).
-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    workerd_rpc_config:record_start_time(),
    workerd_rpc_sup:start_link().

stop(_State) ->
    ok.
