-module(workerd_rpc_provider_pubsub).
-behaviour(workerd_rpc_binding).

-export([invoke/4]).

invoke(<<"publish">>, [Topic, Payload], _Config, Meta) ->
    Worker = maps:get(worker, Meta, <<"unknown">>),
    workerd_rpc_registry:pubsub_publish(Topic, Worker, Payload);
invoke(<<"publish">>, _Args, _Config, _Meta) ->
    {error, <<"invalid_args">>, <<"publish(topic, payload) requires 2 arguments">>};

invoke(<<"history">>, [Topic], _Config, _Meta) ->
    {ok, workerd_rpc_registry:pubsub_history(Topic, 50)};
invoke(<<"history">>, [Topic, Limit], _Config, _Meta) ->
    {ok, workerd_rpc_registry:pubsub_history(Topic, Limit)};
invoke(<<"history">>, _Args, _Config, _Meta) ->
    {error, <<"invalid_args">>, <<"history(topic, limit?) requires 1 or 2 arguments">>};

invoke(<<"topics">>, _Args, _Config, _Meta) ->
    {ok, workerd_rpc_registry:pubsub_topics()};

invoke(Method, _Args, _Config, _Meta) ->
    {error, <<"unknown_method">>, <<"pubsub provider has no method: ", Method/binary>>}.
