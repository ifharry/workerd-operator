-module(workerd_rpc_provider_kv).
-behaviour(workerd_rpc_binding).

-export([invoke/4]).

invoke(<<"get">>, [Key], Config, Meta) ->
    Ns = scoped_ns(Config, Meta),
    case workerd_rpc_registry:kv_get(Ns, Key) of
        {ok, Val} -> {ok, Val};
        {error, not_found} -> {ok, null}
    end;
invoke(<<"get">>, _Args, _Config, _Meta) ->
    {error, <<"invalid_args">>, <<"get(key) requires 1 argument">>};

invoke(<<"put">>, [Key, Value], Config, Meta) ->
    Ns = scoped_ns(Config, Meta),
    ok = workerd_rpc_registry:kv_put(Ns, Key, Value, #{}),
    {ok, true};
invoke(<<"put">>, [Key, Value, Opts], Config, Meta) when is_map(Opts) ->
    Ns = scoped_ns(Config, Meta),
    ok = workerd_rpc_registry:kv_put(Ns, Key, Value, Opts),
    {ok, true};
invoke(<<"put">>, _Args, _Config, _Meta) ->
    {error, <<"invalid_args">>, <<"put(key, value, opts?) requires 2 or 3 arguments">>};

invoke(<<"delete">>, [Key], Config, Meta) ->
    Ns = scoped_ns(Config, Meta),
    ok = workerd_rpc_registry:kv_delete(Ns, Key),
    {ok, true};
invoke(<<"delete">>, _Args, _Config, _Meta) ->
    {error, <<"invalid_args">>, <<"delete(key) requires 1 argument">>};

invoke(<<"incr">>, [Key], Config, Meta) ->
    invoke(<<"incr">>, [Key, 1], Config, Meta);
invoke(<<"incr">>, [Key, Delta], Config, Meta) ->
    Ns = scoped_ns(Config, Meta),
    D = workerd_rpc_config:to_integer(Delta, 1),
    {ok, NewVal} = workerd_rpc_registry:kv_incr(Ns, Key, D),
    {ok, NewVal};
invoke(<<"incr">>, _Args, _Config, _Meta) ->
    {error, <<"invalid_args">>, <<"incr(key, delta?) requires 1 or 2 arguments">>};

invoke(<<"list">>, [], Config, Meta) ->
    invoke(<<"list">>, [<<>>], Config, Meta);
invoke(<<"list">>, [Prefix], Config, Meta) ->
    Ns = scoped_ns(Config, Meta),
    #{keys := Keys} = workerd_rpc_registry:kv_list(Ns, #{<<"prefix">> => Prefix}),
    {ok, Keys};
invoke(<<"list">>, _Args, _Config, _Meta) ->
    {error, <<"invalid_args">>, <<"list(prefix?) accepts 0 or 1 argument">>};

invoke(Method, _Args, _Config, _Meta) ->
    {error, <<"unknown_method">>, <<"kv provider has no method: ", Method/binary>>}.

scoped_ns(Config, Meta) ->
    Ns = maps:get(namespace, Meta, <<"default">>),
    BindingName = maps:get(binding_name, Meta, <<"kv">>),
    Scope = case maps:get(<<"prefix">>, Config, undefined) of
        undefined -> BindingName;
        <<>> -> BindingName;
        P -> workerd_rpc_config:to_binary(P)
    end,
    <<Ns/binary, ":custom_kv:", Scope/binary>>.
