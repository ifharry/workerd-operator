-module(workerd_rpc_dispatch).

-export([
    handle_request/2,
    cluster_status/0
]).

handle_request(Req, AuthOverride) when is_map(Req) ->
    Id = maps:get(<<"id">>, Req, null),
    Token = case AuthOverride of
        undefined -> maps:get(<<"auth_token">>, Req, undefined);
        T -> T
    end,
    case workerd_rpc_config:check_auth(Token) of
        {error, unauthorized} ->
            error_resp(Id, <<"unauthorized">>, <<"Invalid or missing auth token">>);
        ok ->
            Method = workerd_rpc_config:to_binary(maps:get(<<"method">>, Req, <<>>)),
            Params = workerd_rpc_config:ensure_map(maps:get(<<"params">>, Req, #{})),
            case dispatch(Method, Params) of
                {ok, Result} ->
                    ok_resp(Id, Result);
                {error, Code, Message} ->
                    error_resp(Id, Code, Message)
            end
    end;
handle_request(_, _AuthOverride) ->
    error_resp(null, <<"invalid_request">>, <<"Request payload must be a JSON object">>).

cluster_status() ->
    Nodes = [atom_to_binary(N, utf8) || N <- workerd_rpc_registry:cluster_nodes()],
    Peers = [atom_to_binary(N, utf8) || N <- lists:sort(nodes())],
    #{
        <<"node">> => workerd_rpc_config:node_bin(),
        <<"nodes">> => Nodes,
        <<"connected_peers">> => Peers,
        <<"otp_release">> => workerd_rpc_config:otp_release(),
        <<"uptime_ms">> => workerd_rpc_config:uptime_ms(),
        <<"processes">> => erlang:system_info(process_count),
        <<"registered_bindings">> => workerd_rpc_registry:binding_count(),
        <<"active_routes">> => workerd_rpc_registry:route_count(),
        <<"tail_subscribers">> => workerd_rpc_tail:subscriber_count()
    }.

%%%===================================================================
%%% Method Dispatch
%%%===================================================================

dispatch(M, _Params) when M =:= <<"system.ping">>; M =:= <<"ping">> ->
    {ok, #{
        <<"pong">> => true,
        <<"node">> => workerd_rpc_config:node_bin(),
        <<"otp_release">> => workerd_rpc_config:otp_release(),
        <<"uptime_ms">> => workerd_rpc_config:uptime_ms()
    }};

dispatch(M, _Params) when M =:= <<"system.status">>; M =:= <<"cluster.info">> ->
    {ok, cluster_status()};

%% --- Custom Bindings ---

dispatch(M, Params) when M =:= <<"binding.register">>; M =:= <<"binding.upsert">> ->
    BindingType = workerd_rpc_config:to_binary(
        maps:get(<<"binding_type">>, Params, maps:get(<<"name">>, Params, <<>>))
    ),
    case BindingType of
        <<>> ->
            {error, <<"invalid_params">>, <<"binding_type is required">>};
        _ ->
            {ok, Spec} = workerd_rpc_registry:binding_register(Params),
            {ok, #{
                <<"registered">> => true,
                <<"binding_type">> => maps:get(<<"binding_type">>, Spec),
                <<"namespace">> => maps:get(<<"namespace">>, Spec)
            }}
    end;

dispatch(M, Params) when M =:= <<"binding.unregister">>; M =:= <<"binding.delete">> ->
    BindingType = workerd_rpc_config:to_binary(
        maps:get(<<"binding_type">>, Params, maps:get(<<"name">>, Params, <<>>))
    ),
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    case BindingType of
        <<>> ->
            {error, <<"invalid_params">>, <<"binding_type is required">>};
        _ ->
            ok = workerd_rpc_registry:binding_unregister(Ns, BindingType),
            {ok, #{<<"unregistered">> => true}}
    end;

dispatch(<<"binding.list">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<>>),
    {ok, #{<<"bindings">> => workerd_rpc_registry:binding_list(Ns)}};

dispatch(<<"binding.invoke">>, Params) ->
    workerd_rpc_bindings:invoke(Params);

%% --- Worker Routes ---

dispatch(M, Params) when M =:= <<"route.upsert">>; M =:= <<"worker.upsert">> ->
    Worker = workerd_rpc_config:to_binary(
        maps:get(<<"worker">>, Params, maps:get(<<"name">>, Params, <<>>))
    ),
    case Worker of
        <<>> ->
            {error, <<"invalid_params">>, <<"worker is required">>};
        _ ->
            {ok, Route} = workerd_rpc_registry:route_upsert(Params),
            {ok, #{
                <<"upserted">> => true,
                <<"worker">> => maps:get(<<"worker">>, Route),
                <<"namespace">> => maps:get(<<"namespace">>, Route)
            }}
    end;

dispatch(M, Params) when M =:= <<"route.delete">>; M =:= <<"worker.delete">> ->
    Worker = workerd_rpc_config:to_binary(
        maps:get(<<"worker">>, Params, maps:get(<<"name">>, Params, <<>>))
    ),
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    case Worker of
        <<>> ->
            {error, <<"invalid_params">>, <<"worker is required">>};
        _ ->
            ok = workerd_rpc_registry:route_delete(Ns, Worker),
            {ok, #{<<"deleted">> => true}}
    end;

dispatch(M, Params) when M =:= <<"route.resolve">>; M =:= <<"worker.get">> ->
    Worker = workerd_rpc_config:to_binary(
        maps:get(<<"worker">>, Params, maps:get(<<"name">>, Params, <<>>))
    ),
    Ns = maps:get(<<"namespace">>, Params, undefined),
    case Worker of
        <<>> ->
            {error, <<"invalid_params">>, <<"worker is required">>};
        _ ->
            case workerd_rpc_registry:route_resolve(Ns, Worker) of
                {ok, Route} ->
                    {ok, #{<<"found">> => true, <<"route">> => Route}};
                {error, not_found} ->
                    {ok, #{<<"found">> => false, <<"route">> => null}}
            end
    end;

dispatch(M, Params) when M =:= <<"route.list">>; M =:= <<"worker.list">> ->
    Ns = maps:get(<<"namespace">>, Params, <<>>),
    {ok, #{<<"routes">> => workerd_rpc_registry:route_list(Ns)}};

%% --- Tail Events ---

dispatch(<<"tail.publish">>, Params) ->
    Worker = workerd_rpc_config:to_binary(maps:get(<<"worker">>, Params, <<>>)),
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    Events = case maps:get(<<"events">>, Params, []) of
        L when is_list(L) -> L;
        Single -> [Single]
    end,
    case Worker of
        <<>> ->
            {error, <<"invalid_params">>, <<"worker is required">>};
        _ ->
            {ok, Accepted, Subs} = workerd_rpc_tail:publish(Worker, Ns, Events),
            {ok, #{<<"accepted">> => Accepted, <<"subscribers">> => Subs}}
    end;

dispatch(<<"tail.history">>, Params) ->
    Worker = workerd_rpc_config:to_binary(maps:get(<<"worker">>, Params, <<>>)),
    Limit = maps:get(<<"limit">>, Params, 50),
    case Worker of
        <<>> ->
            {error, <<"invalid_params">>, <<"worker is required">>};
        _ ->
            {ok, #{<<"events">> => workerd_rpc_tail:history(Worker, Limit)}}
    end;

%% --- Direct KV RPC ---

dispatch(<<"kv.get">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    Key = workerd_rpc_config:to_binary(maps:get(<<"key">>, Params, <<>>)),
    case Key of
        <<>> ->
            {error, <<"invalid_params">>, <<"key is required">>};
        _ ->
            case workerd_rpc_registry:kv_get(Ns, Key) of
                {ok, Val} -> {ok, #{<<"found">> => true, <<"value">> => Val}};
                {error, not_found} -> {ok, #{<<"found">> => false, <<"value">> => null}}
            end
    end;

dispatch(<<"kv.put">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    Key = workerd_rpc_config:to_binary(maps:get(<<"key">>, Params, <<>>)),
    Val = maps:get(<<"value">>, Params, <<>>),
    case Key of
        <<>> ->
            {error, <<"invalid_params">>, <<"key is required">>};
        _ ->
            ok = workerd_rpc_registry:kv_put(Ns, Key, Val, Params),
            {ok, #{<<"ok">> => true}}
    end;

dispatch(<<"kv.delete">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    Key = workerd_rpc_config:to_binary(maps:get(<<"key">>, Params, <<>>)),
    case Key of
        <<>> ->
            {error, <<"invalid_params">>, <<"key is required">>};
        _ ->
            ok = workerd_rpc_registry:kv_delete(Ns, Key),
            {ok, #{<<"deleted">> => true}}
    end;

dispatch(<<"kv.incr">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    Key = workerd_rpc_config:to_binary(maps:get(<<"key">>, Params, <<>>)),
    Delta = workerd_rpc_config:to_integer(maps:get(<<"delta">>, Params, 1), 1),
    case Key of
        <<>> ->
            {error, <<"invalid_params">>, <<"key is required">>};
        _ ->
            {ok, NewVal} = workerd_rpc_registry:kv_incr(Ns, Key, Delta),
            {ok, #{<<"value">> => NewVal}}
    end;

dispatch(<<"kv.list">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    #{keys := Keys, list_complete := Complete, cursor := Cursor} = workerd_rpc_registry:kv_list(Ns, Params),
    Base = #{
        <<"keys">> => [#{<<"name">> => K} || K <- Keys],
        <<"list_complete">> => Complete
    },
    Result = case Cursor of
        undefined -> Base;
        C -> Base#{<<"cursor">> => C}
    end,
    {ok, Result};

dispatch(<<>>, _Params) ->
    {error, <<"invalid_request">>, <<"method is required">>};

dispatch(Method, _Params) ->
    {error, <<"unknown_method">>, <<"Unknown RPC method: ", Method/binary>>}.

%%%===================================================================
%%% Response Envelopes
%%%===================================================================

ok_resp(Id, Result) ->
    #{
        <<"id">> => Id,
        <<"ok">> => true,
        <<"result">> => Result
    }.

error_resp(Id, Code, Message) ->
    #{
        <<"id">> => Id,
        <<"ok">> => false,
        <<"error">> => #{
            <<"code">> => Code,
            <<"message">> => Message
        }
    }.
