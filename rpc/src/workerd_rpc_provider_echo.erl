-module(workerd_rpc_provider_echo).
-behaviour(workerd_rpc_binding).

-export([invoke/4]).

invoke(<<"ping">>, _Args, _Config, _Meta) ->
    {ok, #{
        <<"pong">> => true,
        <<"node">> => workerd_rpc_config:node_bin(),
        <<"timestamp_ms">> => erlang:system_time(millisecond)
    }};

invoke(<<"echo">>, Args, Config, Meta) ->
    {ok, #{
        <<"args">> => Args,
        <<"worker">> => maps:get(worker, Meta, <<"unknown">>),
        <<"binding">> => maps:get(binding_name, Meta, <<"ECHO">>),
        <<"config">> => Config
    }};

invoke(<<"add">>, [A, B], _Config, _Meta) when is_number(A), is_number(B) ->
    {ok, A + B};
invoke(<<"add">>, _Args, _Config, _Meta) ->
    {error, <<"invalid_args">>, <<"add(a, b) requires two numeric arguments">>};

invoke(<<"info">>, _Args, Config, Meta) ->
    {ok, #{
        <<"worker">> => maps:get(worker, Meta, <<"unknown">>),
        <<"binding_name">> => maps:get(binding_name, Meta, <<>>),
        <<"binding_type">> => maps:get(binding_type, Meta, <<>>),
        <<"config">> => Config,
        <<"otp_release">> => workerd_rpc_config:otp_release(),
        <<"node">> => workerd_rpc_config:node_bin()
    }};

invoke(Method, _Args, _Config, _Meta) ->
    {error, <<"unknown_method">>, <<"echo provider has no method: ", Method/binary>>}.
