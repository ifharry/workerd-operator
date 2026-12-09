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
    Leader = case whereis(workerd_rpc_leader) of
        undefined -> #{};
        _ -> workerd_rpc_leader:status()
    end,
    #{
        <<"node">> => workerd_rpc_config:node_bin(),
        <<"nodes">> => Nodes,
        <<"connected_peers">> => Peers,
        <<"otp_release">> => workerd_rpc_config:otp_release(),
        <<"uptime_ms">> => workerd_rpc_config:uptime_ms(),
        <<"processes">> => erlang:system_info(process_count),
        <<"registered_bindings">> => workerd_rpc_registry:binding_count(),
        <<"active_routes">> => workerd_rpc_registry:route_count(),
        <<"tail_subscribers">> => workerd_rpc_tail:subscriber_count(),
        <<"pop_id">> => maps:get(<<"pop_id">>, workerd_rpc_federation:pop_info(), workerd_rpc_config:pop_id()),
        <<"local_leader">> => maps:get(<<"local_leader">>, Leader, workerd_rpc_config:node_bin()),
        <<"global_leader_pop">> => maps:get(<<"global_leader_pop">>, Leader, workerd_rpc_config:pop_id()),
        <<"storage_backends">> => workerd_rpc_config:storage_backends()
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

%% --- Phase 6: 26-Binding Native Plugin Catalog & Invocation ---

dispatch(M, Params) when M =:= <<"binding.catalog">>; M =:= <<"native_binding.catalog">> ->
    Catalog = workerd_native_bindings:catalog(Params),
    EnabledCount = length([E || E <- Catalog, maps:get(<<"enabled">>, E, false) =:= true]),
    {ok, #{
        <<"bindings">> => Catalog,
        <<"total_count">> => length(Catalog),
        <<"enabled_count">> => EnabledCount
    }};

dispatch(M, Params) when M =:= <<"binding.native_call">>; M =:= <<"native_binding.invoke">> ->
    Key = workerd_rpc_config:to_binary(maps:get(<<"key">>, Params, maps:get(<<"binding">>, Params, <<>>))),
    Op = workerd_rpc_config:to_binary(maps:get(<<"op">>, Params, maps:get(<<"method">>, Params, <<>>))),
    Payload = workerd_rpc_config:ensure_map(maps:get(<<"payload">>, Params, maps:get(<<"params">>, Params, #{}))),
    Meta0 = workerd_rpc_config:ensure_map(maps:get(<<"meta">>, Params, #{})),
    Meta = maps:merge(
        #{
            <<"worker">> => workerd_rpc_config:to_binary(maps:get(<<"worker">>, Params, <<"unknown">>)),
            <<"namespace">> => workerd_rpc_config:to_binary(maps:get(<<"namespace">>, Params, <<"default">>)),
            <<"binding_name">> => workerd_rpc_config:to_binary(maps:get(<<"binding_name">>, Params, Key))
        },
        Meta0
    ),
    case {Key, Op} of
        {<<>>, _} ->
            {error, <<"invalid_params">>, <<"key is required">>};
        {_, <<>>} ->
            {error, <<"invalid_params">>, <<"op is required">>};
        _ ->
            workerd_native_bindings:invoke(Key, Op, Payload, Meta)
    end;

dispatch(M, _Params) when M =:= <<"binding.refresh">>; M =:= <<"native_binding.refresh">> ->
    {ok, Count} = workerd_native_bindings:refresh(),
    {ok, #{<<"refreshed">> => true, <<"total_count">> => Count}};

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

%% --- Phase 6: Custom Domains, Custom Routes & Cloudflare Route Matching ---

dispatch(<<"domain.upsert">>, Params) ->
    case workerd_rpc_registry:domain_upsert(Params) of
        {ok, Domain} ->
            {ok, #{<<"upserted">> => true, <<"domain">> => Domain}};
        {error, Code, Msg} ->
            {error, Code, Msg}
    end;

dispatch(<<"domain.delete">>, Params) ->
    case workerd_rpc_registry:domain_delete(Params) of
        {ok, Deleted} ->
            {ok, #{<<"deleted">> => Deleted}};
        {error, Code, Msg} ->
            {error, Code, Msg}
    end;

dispatch(<<"domain.list">>, Params) ->
    Worker = maps:get(<<"worker">>, Params, maps:get(<<"worker_name">>, Params, <<>>)),
    {ok, #{<<"domains">> => workerd_rpc_registry:domain_list(Worker)}};

dispatch(M, Params) when M =:= <<"route.pattern_upsert">>; M =:= <<"route_pattern.upsert">> ->
    case workerd_rpc_registry:route_pattern_upsert(Params) of
        {ok, Route} ->
            {ok, #{<<"upserted">> => true, <<"route">> => Route}};
        {error, Code, Msg} ->
            {error, Code, Msg}
    end;

dispatch(M, Params) when M =:= <<"route.pattern_delete">>; M =:= <<"route_pattern.delete">> ->
    {ok, Deleted} = workerd_rpc_registry:route_pattern_delete(Params),
    {ok, #{<<"deleted">> => Deleted}};

dispatch(M, Params) when M =:= <<"route.pattern_list">>; M =:= <<"route_pattern.list">> ->
    Worker = maps:get(<<"worker">>, Params, maps:get(<<"worker_name">>, Params, <<>>)),
    {ok, #{<<"routes">> => workerd_rpc_registry:route_pattern_list(Worker)}};

dispatch(<<"route.match">>, Params) ->
    Host = maps:get(<<"host">>, Params, maps:get(<<"hostname">>, Params, <<>>)),
    Path = maps:get(<<"path">>, Params, <<"/">>),
    {ok, workerd_rpc_registry:route_match(Host, Path, Params)};

%% --- Phase 6: Isolate Concurrency Autoscaling & Live Worker Metrics ---

dispatch(<<"scaling.set_policy">>, Params) ->
    Worker = workerd_rpc_config:to_binary(maps:get(<<"worker">>, Params, maps:get(<<"worker_name">>, Params, <<>>))),
    case Worker of
        <<>> ->
            {error, <<"invalid_params">>, <<"worker is required">>};
        _ ->
            PolicyParams = case maps:get(<<"policy">>, Params, undefined) of
                P when is_map(P) -> maps:merge(Params, P);
                _ -> Params
            end,
            workerd_rpc_autoscaler:set_policy(Worker, PolicyParams)
    end;

dispatch(<<"scaling.get_policy">>, Params) ->
    Worker = workerd_rpc_config:to_binary(maps:get(<<"worker">>, Params, maps:get(<<"worker_name">>, Params, <<>>))),
    case Worker of
        <<>> ->
            {error, <<"invalid_params">>, <<"worker is required">>};
        _ ->
            {ok, Policy} = workerd_rpc_autoscaler:get_policy(Worker),
            {ok, #{<<"worker">> => Worker, <<"policy">> => Policy}}
    end;

dispatch(<<"scaling.status">>, Params) ->
    Worker = workerd_rpc_config:to_binary(maps:get(<<"worker">>, Params, maps:get(<<"worker_name">>, Params, <<>>))),
    case Worker of
        <<>> ->
            {ok, #{<<"workers">> => workerd_rpc_autoscaler:status_all()}};
        _ ->
            workerd_rpc_autoscaler:status(Worker)
    end;

dispatch(<<"scaling.record_request">>, Params) ->
    Worker = workerd_rpc_config:to_binary(maps:get(<<"worker">>, Params, maps:get(<<"worker_name">>, Params, <<>>))),
    case Worker of
        <<>> ->
            {error, <<"invalid_params">>, <<"worker is required">>};
        _ ->
            workerd_rpc_autoscaler:record_request(Worker, Params)
    end;

dispatch(<<"scaling.record_event">>, Params) ->
    Worker = workerd_rpc_config:to_binary(maps:get(<<"worker">>, Params, maps:get(<<"worker_name">>, Params, <<>>))),
    case Worker of
        <<>> ->
            {error, <<"invalid_params">>, <<"worker is required">>};
        _ ->
            workerd_rpc_autoscaler:record_event(Worker, Params)
    end;

dispatch(<<"metrics.report">>, Params) ->
    Worker = workerd_rpc_config:to_binary(maps:get(<<"worker">>, Params, maps:get(<<"worker_name">>, Params, <<>>))),
    case Worker of
        <<>> ->
            {error, <<"invalid_params">>, <<"worker is required">>};
        _ ->
            workerd_rpc_autoscaler:report_metrics(Worker, Params)
    end;

dispatch(<<"metrics.get">>, Params) ->
    Worker = workerd_rpc_config:to_binary(maps:get(<<"worker">>, Params, maps:get(<<"worker_name">>, Params, <<>>))),
    case Worker of
        <<>> ->
            {error, <<"invalid_params">>, <<"worker is required">>};
        _ ->
            workerd_rpc_autoscaler:get_metrics(Worker)
    end;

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

%% --- Phase 4/5: Multi-POP, Lag Matrix, Leader Election & Worker Versions ---

dispatch(<<"pop.status">>, _Params) ->
    {ok, workerd_rpc_federation:status()};

dispatch(<<"pop.lag_matrix">>, _Params) ->
    {ok, workerd_rpc_federation:lag_matrix()};

dispatch(<<"pop.configure">>, Params) ->
    {ok, workerd_rpc_federation:configure(Params)};

dispatch(<<"pop.peers">>, _Params) ->
    {ok, #{<<"peers">> => workerd_rpc_federation:peers()}};

dispatch(<<"pop.peer_add">>, Params) ->
    {ok, workerd_rpc_federation:add_peer(Params)};

dispatch(<<"pop.peer_remove">>, Params) ->
    PeerId = maps:get(<<"id">>, Params, <<>>),
    {ok, workerd_rpc_federation:remove_peer(PeerId)};

dispatch(<<"pop.sync">>, _Params) ->
    {ok, workerd_rpc_federation:sync_now()};

dispatch(<<"leader.status">>, _Params) ->
    {ok, workerd_rpc_leader:status()};

dispatch(<<"leader.step_down">>, _Params) ->
    {ok, workerd_rpc_leader:step_down()};

dispatch(<<"version.publish">>, Params) ->
    {ok, Ver} = workerd_rpc_federation:version_publish(Params),
    {ok, #{<<"published">> => true, <<"version">> => Ver}};

dispatch(M, _Params) when M =:= <<"version.list">>; M =:= <<"version.list_replicated">> ->
    {ok, #{<<"versions">> => workerd_rpc_federation:version_list()}};

dispatch(<<"version.get">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    Script = maps:get(<<"script_name">>, Params, maps:get(<<"worker">>, Params, <<>>)),
    case workerd_rpc_federation:version_get(Ns, Script) of
        {ok, Ver} -> {ok, #{<<"found">> => true, <<"version">> => Ver}};
        {error, not_found} -> {ok, #{<<"found">> => false, <<"version">> => null}}
    end;

%% --- Phase 4: Durable Objects ---

dispatch(<<"do.storage_get">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    ObjId = maps:get(<<"object_id">>, Params, <<>>),
    case maps:get(<<"keys">>, Params, undefined) of
        Keys when is_list(Keys) ->
            {ok, Map} = workerd_rpc_do:storage_get(Ns, ObjId, Keys),
            {ok, #{<<"values">> => Map}};
        _ ->
            Key = workerd_rpc_config:to_binary(maps:get(<<"key">>, Params, <<>>)),
            case workerd_rpc_do:storage_get(Ns, ObjId, Key) of
                {ok, Val} -> {ok, #{<<"found">> => true, <<"value">> => Val}};
                {error, not_found} -> {ok, #{<<"found">> => false, <<"value">> => null}}
            end
    end;

dispatch(<<"do.storage_put">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    ObjId = maps:get(<<"object_id">>, Params, <<>>),
    Entries = case maps:get(<<"entries">>, Params, undefined) of
        M when is_map(M) -> M;
        _ -> #{maps:get(<<"key">>, Params, <<>>) => maps:get(<<"value">>, Params, null)}
    end,
    ok = workerd_rpc_do:storage_put(Ns, ObjId, Entries),
    {ok, #{<<"ok">> => true}};

dispatch(<<"do.storage_delete">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    ObjId = maps:get(<<"object_id">>, Params, <<>>),
    case maps:get(<<"all">>, Params, false) of
        true ->
            {ok, N} = workerd_rpc_do:storage_delete_all(Ns, ObjId),
            {ok, #{<<"deleted">> => N}};
        _ ->
            Keys = case maps:get(<<"keys">>, Params, undefined) of
                L when is_list(L) -> L;
                _ -> [maps:get(<<"key">>, Params, <<>>)]
            end,
            {ok, N} = workerd_rpc_do:storage_delete(Ns, ObjId, Keys),
            {ok, #{<<"deleted">> => N}}
    end;

dispatch(<<"do.storage_list">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    ObjId = maps:get(<<"object_id">>, Params, <<>>),
    {ok, Entries} = workerd_rpc_do:storage_list(Ns, ObjId, Params),
    {ok, #{<<"entries">> => Entries}};

dispatch(<<"do.storage_transaction">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    ObjId = maps:get(<<"object_id">>, Params, <<>>),
    Ops = maps:get(<<"ops">>, Params, []),
    {ok, Results} = workerd_rpc_do:storage_transaction(Ns, ObjId, Ops),
    {ok, #{<<"ok">> => true, <<"results">> => Results}};

dispatch(<<"do.alarm_set">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    ObjId = maps:get(<<"object_id">>, Params, <<>>),
    Sched = maps:get(<<"scheduled_ms">>, Params,
                maps:get(<<"scheduled_time_ms">>, Params,
                    maps:get(<<"scheduledTime">>, Params, erlang:system_time(millisecond)))),
    Target = maps:get(<<"target_url">>, Params, <<>>),
    ok = workerd_rpc_do:alarm_set(Ns, ObjId, Sched, Target),
    {ok, #{<<"ok">> => true}};

dispatch(<<"do.alarm_get">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    ObjId = maps:get(<<"object_id">>, Params, <<>>),
    {ok, Alarm} = workerd_rpc_do:alarm_get(Ns, ObjId),
    {ok, #{<<"scheduled_ms">> => Alarm}};

dispatch(<<"do.alarm_delete">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    ObjId = maps:get(<<"object_id">>, Params, <<>>),
    ok = workerd_rpc_do:alarm_delete(Ns, ObjId),
    {ok, #{<<"deleted">> => true}};

dispatch(<<"do.lock_acquire">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    ObjId = maps:get(<<"object_id">>, Params, <<>>),
    Owner = maps:get(<<"owner">>, Params, workerd_rpc_config:node_bin()),
    Ttl = maps:get(<<"ttl_ms">>, Params, 10000),
    case workerd_rpc_do:lock_acquire(Ns, ObjId, Owner, Ttl) of
        {ok, Res} -> {ok, Res};
        {error, locked, CurOwner, Exp} ->
            {ok, #{<<"acquired">> => false, <<"owner">> => CurOwner, <<"expires_at_ms">> => Exp}}
    end;

dispatch(<<"do.lock_release">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    ObjId = maps:get(<<"object_id">>, Params, <<>>),
    Token = maps:get(<<"token">>, Params, <<>>),
    {ok, Released} = workerd_rpc_do:lock_release(Ns, ObjId, Token),
    {ok, #{<<"released">> => Released}};

%% --- Phase 4: R2 Object Storage & Storage Backends ---

dispatch(<<"storage.backends">>, _Params) ->
    {ok, workerd_rpc_config:storage_backends()};

dispatch(<<"r2.configure_bucket">>, Params) ->
    Bucket = maps:get(<<"bucket">>, Params, <<>>),
    case Bucket of
        <<>> -> {error, <<"invalid_params">>, <<"bucket is required">>};
        _ -> workerd_rpc_r2:configure_bucket(Bucket, Params)
    end;

dispatch(<<"r2.get_backing">>, Params) ->
    Bucket = maps:get(<<"bucket">>, Params, <<>>),
    case Bucket of
        <<>> -> {error, <<"invalid_params">>, <<"bucket is required">>};
        _ -> workerd_rpc_r2:get_backing(Bucket)
    end;

dispatch(<<"r2.bucket_create">>, Params) ->
    {ok, Meta} = workerd_rpc_r2:bucket_create(maps:get(<<"bucket">>, Params, <<"default">>)),
    {ok, #{<<"bucket">> => Meta}};

dispatch(<<"r2.bucket_delete">>, Params) ->
    ok = workerd_rpc_r2:bucket_delete(maps:get(<<"bucket">>, Params, <<"default">>)),
    {ok, #{<<"deleted">> => true}};

dispatch(<<"r2.bucket_list">>, _Params) ->
    {ok, #{<<"buckets">> => workerd_rpc_r2:bucket_list()}};

dispatch(<<"r2.put">>, Params) ->
    Bucket = maps:get(<<"bucket">>, Params, <<"default">>),
    Key = maps:get(<<"key">>, Params, <<>>),
    Body = case maps:get(<<"body_b64">>, Params, undefined) of
        undefined -> workerd_rpc_config:to_binary(maps:get(<<"body">>, Params, <<>>));
        B64 -> base64:decode(workerd_rpc_config:to_binary(B64))
    end,
    workerd_rpc_r2:put_object(Bucket, Key, Body, Params);

dispatch(<<"r2.get">>, Params) ->
    Bucket = maps:get(<<"bucket">>, Params, <<"default">>),
    Key = maps:get(<<"key">>, Params, <<>>),
    case workerd_rpc_r2:get_object(Bucket, Key) of
        {ok, #{body := Body} = Obj} ->
            {ok, #{
                <<"found">> => true,
                <<"key">> => maps:get(key, Obj),
                <<"size">> => maps:get(size, Obj),
                <<"etag">> => maps:get(etag, Obj),
                <<"http_metadata">> => maps:get(http_metadata, Obj),
                <<"custom_metadata">> => maps:get(custom_metadata, Obj),
                <<"body_b64">> => base64:encode(Body)
            }};
        {error, not_found} ->
            {ok, #{<<"found">> => false}};
        {error, Code, Msg} ->
            {error, Code, Msg}
    end;

dispatch(<<"r2.head">>, Params) ->
    Bucket = maps:get(<<"bucket">>, Params, <<"default">>),
    Key = maps:get(<<"key">>, Params, <<>>),
    case workerd_rpc_r2:head_object(Bucket, Key) of
        {ok, Obj} ->
            {ok, #{
                <<"found">> => true,
                <<"key">> => maps:get(key, Obj),
                <<"size">> => maps:get(size, Obj),
                <<"etag">> => maps:get(etag, Obj),
                <<"http_metadata">> => maps:get(http_metadata, Obj),
                <<"custom_metadata">> => maps:get(custom_metadata, Obj)
            }};
        {error, not_found} ->
            {ok, #{<<"found">> => false}};
        {error, Code, Msg} ->
            {error, Code, Msg}
    end;

dispatch(<<"r2.delete">>, Params) ->
    Bucket = maps:get(<<"bucket">>, Params, <<"default">>),
    Keys = case maps:get(<<"keys">>, Params, undefined) of
        L when is_list(L) -> L;
        _ -> [maps:get(<<"key">>, Params, <<>>)]
    end,
    case workerd_rpc_r2:delete_objects(Bucket, Keys) of
        ok -> {ok, #{<<"deleted">> => true}};
        {error, Code, Msg} -> {error, Code, Msg}
    end;

dispatch(<<"r2.list">>, Params) ->
    Bucket = maps:get(<<"bucket">>, Params, <<"default">>),
    workerd_rpc_r2:list_objects(Bucket, Params);

%% --- Phase 4: D1 SQL Database ---

dispatch(<<"d1.create">>, Params) ->
    {ok, Meta} = workerd_rpc_d1:db_create(maps:get(<<"database">>, Params, maps:get(<<"name">>, Params, <<"default">>))),
    {ok, #{<<"database">> => Meta}};

dispatch(<<"d1.delete">>, Params) ->
    ok = workerd_rpc_d1:db_delete(maps:get(<<"database">>, Params, maps:get(<<"name">>, Params, <<"default">>))),
    {ok, #{<<"deleted">> => true}};

dispatch(<<"d1.list">>, _Params) ->
    {ok, #{<<"databases">> => workerd_rpc_d1:db_list()}};

dispatch(<<"d1.query">>, Params) ->
    Db = maps:get(<<"database">>, Params, <<"default">>),
    Sql = maps:get(<<"sql">>, Params, <<>>),
    BindParams = case maps:get(<<"params">>, Params, []) of
        L when is_list(L) -> L;
        _ -> []
    end,
    workerd_rpc_d1:query(Db, Sql, BindParams);

dispatch(<<"d1.batch">>, Params) ->
    Db = maps:get(<<"database">>, Params, <<"default">>),
    Stmts = maps:get(<<"statements">>, Params, []),
    workerd_rpc_d1:batch(Db, Stmts);

dispatch(<<"d1.exec">>, Params) ->
    Db = maps:get(<<"database">>, Params, <<"default">>),
    Sql = maps:get(<<"sql">>, Params, <<>>),
    workerd_rpc_d1:exec(Db, Sql);

%% --- Phase 4: Queue, Analytics, RateLimit, Hyperdrive, Cron ---

dispatch(<<"queue.send">>, Params) ->
    Q = maps:get(<<"queue">>, Params, <<"default">>),
    Msg = maps:get(<<"message">>, Params, maps:get(<<"body">>, Params, #{})),
    {ok, N} = workerd_rpc_queue:enqueue(Q, Msg),
    {ok, #{<<"ok">> => true, <<"accepted">> => N}};

dispatch(<<"queue.send_batch">>, Params) ->
    Q = maps:get(<<"queue">>, Params, <<"default">>),
    Msgs = maps:get(<<"messages">>, Params, []),
    {ok, N} = workerd_rpc_queue:enqueue_batch(Q, Msgs),
    {ok, #{<<"ok">> => true, <<"accepted">> => N}};

dispatch(<<"queue.register_consumer">>, Params) ->
    Q = maps:get(<<"queue">>, Params, <<"default">>),
    {ok, Consumer} = workerd_rpc_queue:register_consumer(Q, Params),
    {ok, #{<<"registered">> => true, <<"consumer">> => Consumer}};

dispatch(<<"queue.stats">>, Params) ->
    Q = maps:get(<<"queue">>, Params, <<"default">>),
    {ok, workerd_rpc_queue:stats(Q)};

dispatch(<<"queue.list">>, Params) ->
    Q = maps:get(<<"queue">>, Params, <<"default">>),
    Limit = maps:get(<<"limit">>, Params, 100),
    {ok, #{<<"messages">> => workerd_rpc_registry:queue_list(Q, Limit)}};

dispatch(<<"analytics.write">>, Params) ->
    Ds = maps:get(<<"dataset">>, Params, <<"default">>),
    workerd_rpc_analytics:write_data_point(Ds, Params);

dispatch(<<"analytics.query">>, Params) ->
    Ds = maps:get(<<"dataset">>, Params, <<"default">>),
    workerd_rpc_analytics:query(Ds, Params);

dispatch(<<"analytics.datasets">>, _Params) ->
    {ok, #{<<"datasets">> => workerd_rpc_analytics:datasets()}};

dispatch(<<"ratelimit.check">>, Params) ->
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    Key = maps:get(<<"key">>, Params, <<"default">>),
    Limit = maps:get(<<"limit">>, Params, 60),
    Period = maps:get(<<"period">>, Params, 60),
    workerd_rpc_ratelimit:check(Ns, Key, Limit, Period);

dispatch(<<"hyperdrive.upsert">>, Params) ->
    Id = maps:get(<<"id">>, Params, <<"default">>),
    {ok, Cfg} = workerd_rpc_hyperdrive:upsert(Id, Params),
    {ok, #{<<"hyperdrive">> => Cfg}};

dispatch(<<"hyperdrive.get">>, Params) ->
    Id = maps:get(<<"id">>, Params, <<"default">>),
    case workerd_rpc_hyperdrive:get(Id) of
        {ok, Cfg} -> {ok, #{<<"found">> => true, <<"hyperdrive">> => Cfg}};
        {error, not_found} -> {ok, #{<<"found">> => false, <<"hyperdrive">> => null}}
    end;

dispatch(<<"hyperdrive.delete">>, Params) ->
    ok = workerd_rpc_hyperdrive:delete(maps:get(<<"id">>, Params, <<"default">>)),
    {ok, #{<<"deleted">> => true}};

dispatch(<<"hyperdrive.list">>, _Params) ->
    {ok, #{<<"hyperdrives">> => workerd_rpc_hyperdrive:list()}};

dispatch(<<"cron.upsert">>, Params) ->
    Worker = maps:get(<<"worker">>, Params, <<>>),
    Ns = maps:get(<<"namespace">>, Params, <<"default">>),
    Crons = maps:get(<<"crons">>, Params, []),
    Target = maps:get(<<"target_url">>, Params, <<>>),
    case Worker of
        <<>> -> {error, <<"invalid_params">>, <<"worker is required">>};
        _ ->
            {ok, Spec} = workerd_rpc_cron:upsert(Worker, Ns, Crons, Target),
            {ok, #{<<"upserted">> => true, <<"schedule">> => Spec}}
    end;

dispatch(<<"cron.delete">>, Params) ->
    ok = workerd_rpc_cron:delete(maps:get(<<"worker">>, Params, <<>>)),
    {ok, #{<<"deleted">> => true}};

dispatch(<<"cron.list">>, _Params) ->
    {ok, #{<<"schedules">> => workerd_rpc_cron:list()}};

dispatch(<<"cron.trigger">>, Params) ->
    Worker = maps:get(<<"worker">>, Params, <<>>),
    Cron = maps:get(<<"cron">>, Params, <<"* * * * *">>),
    workerd_rpc_cron:trigger(Worker, Cron);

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
