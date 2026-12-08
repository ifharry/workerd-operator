-module(workerd_rpc_bindings).

-export([
    invoke/1,
    resolve_provider_module/1
]).

-define(DEFAULT_TIMEOUT_MS, 5000).

invoke(Params) when is_map(Params) ->
    Worker = workerd_rpc_config:to_binary(maps:get(<<"worker">>, Params, <<"unknown">>)),
    Namespace = case maps:get(<<"namespace">>, Params, <<"default">>) of
        undefined -> <<"default">>;
        <<>> -> <<"default">>;
        Ns -> workerd_rpc_config:to_binary(Ns)
    end,
    BindingType = workerd_rpc_config:to_binary(maps:get(<<"binding_type">>, Params, <<>>)),
    BindingName = workerd_rpc_config:to_binary(maps:get(<<"binding_name">>, Params, BindingType)),
    Method = workerd_rpc_config:to_binary(maps:get(<<"method">>, Params, <<>>)),
    Args = case maps:get(<<"args">>, Params, []) of
        L when is_list(L) -> L;
        Single -> [Single]
    end,
    CallConfig = workerd_rpc_config:ensure_map(maps:get(<<"config">>, Params, #{})),

    case {BindingType, Method} of
        {<<>>, _} ->
            {error, <<"invalid_params">>, <<"binding_type is required">>};
        {_, <<>>} ->
            {error, <<"invalid_params">>, <<"method is required">>};
        _ ->
            case workerd_rpc_registry:binding_resolve(Namespace, BindingType) of
                {error, not_found} ->
                    {error, <<"binding_not_found">>,
                     <<"Unknown custom binding type: ", BindingType/binary>>};
                {ok, Spec} ->
                    Provider = maps:get(<<"provider">>, Spec, #{}),
                    Kind = maps:get(<<"kind">>, Provider, <<"echo">>),
                    DefaultConfig = workerd_rpc_config:ensure_map(maps:get(<<"default_config">>, Provider, #{})),
                    MergedConfig = maps:merge(DefaultConfig, CallConfig),
                    TimeoutMs = max(100, workerd_rpc_config:to_integer(
                        maps:get(<<"timeout_ms">>, Provider, ?DEFAULT_TIMEOUT_MS),
                        ?DEFAULT_TIMEOUT_MS
                    )),
                    Meta = #{
                        worker => Worker,
                        namespace => Namespace,
                        binding_type => BindingType,
                        binding_name => BindingName,
                        provider => Provider
                    },
                    case resolve_provider_module(Kind) of
                        {ok, Mod} ->
                            execute_isolated(Mod, Method, Args, MergedConfig, Meta, TimeoutMs);
                        {error, unknown_provider} ->
                            {error, <<"unknown_provider">>,
                             <<"Unsupported provider kind: ", Kind/binary>>}
                    end
            end
    end.

resolve_provider_module(<<"echo">>) -> {ok, workerd_rpc_provider_echo};
resolve_provider_module(<<"kv">>) -> {ok, workerd_rpc_provider_kv};
resolve_provider_module(<<"pubsub">>) -> {ok, workerd_rpc_provider_pubsub};
resolve_provider_module(<<"redis">>) -> {ok, workerd_rpc_provider_redis};
resolve_provider_module(<<"http_service">>) -> {ok, workerd_rpc_provider_http};
resolve_provider_module(<<"http">>) -> {ok, workerd_rpc_provider_http};
resolve_provider_module(Kind) when is_binary(Kind) ->
    try binary_to_existing_atom(Kind, utf8) of
        Mod ->
            case code:ensure_loaded(Mod) of
                {module, Mod} ->
                    case erlang:function_exported(Mod, invoke, 4) of
                        true -> {ok, Mod};
                        false -> {error, unknown_provider}
                    end;
                _ ->
                    {error, unknown_provider}
            end
    catch
        error:badarg ->
            {error, unknown_provider}
    end;
resolve_provider_module(_) ->
    {error, unknown_provider}.

%%%===================================================================
%%% Fault-isolated execution with strict timeout
%%%===================================================================

execute_isolated(Mod, Method, Args, Config, Meta, TimeoutMs) ->
    Caller = self(),
    Ref = make_ref(),
    {Pid, MonRef} = spawn_monitor(fun() ->
        Res = try
            Mod:invoke(Method, Args, Config, Meta)
        catch
            Class:Reason ->
                Msg = iolist_to_binary(io_lib:format("Provider ~p crashed: ~p:~p", [Mod, Class, Reason])),
                {error, <<"provider_error">>, Msg}
        end,
        Caller ! {Ref, Res}
    end),
    receive
        {Ref, Result} ->
            erlang:demonitor(MonRef, [flush]),
            Result;
        {'DOWN', MonRef, process, Pid, Reason} ->
            Msg = iolist_to_binary(io_lib:format("Provider process exited: ~p", [Reason])),
            {error, <<"provider_crash">>, Msg}
    after TimeoutMs ->
        erlang:demonitor(MonRef, [flush]),
        exit(Pid, kill),
        flush_ref(Ref),
        Msg = iolist_to_binary(io_lib:format("Binding invocation timed out after ~pms", [TimeoutMs])),
        {error, <<"provider_timeout">>, Msg}
    end.

flush_ref(Ref) ->
    receive
        {Ref, _} -> ok
    after 0 ->
        ok
    end.
