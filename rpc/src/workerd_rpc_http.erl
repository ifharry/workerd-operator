-module(workerd_rpc_http).
-behaviour(gen_server).

-export([
    start_link/0,
    port/0
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-define(MAX_HEADER_BYTES, 65536).
-define(MAX_BODY_BYTES, 16777216). %% 16 MiB
-define(REQ_TIMEOUT_MS, 30000).

-record(state, {
    lsock :: gen_tcp:socket(),
    port :: inet:port_number(),
    acceptor :: pid()
}).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

port() ->
    gen_server:call(?MODULE, port).

init([]) ->
    Port = workerd_rpc_config:http_port(),
    Opts = [
        binary,
        {packet, raw},
        {active, false},
        {reuseaddr, true},
        {nodelay, true},
        {backlog, 256}
    ],
    case gen_tcp:listen(Port, Opts) of
        {ok, LSock} ->
            {ok, BoundPort} = inet:port(LSock),
            Acceptor = spawn_link(fun() -> accept_loop(LSock) end),
            {ok, #state{lsock = LSock, port = BoundPort, acceptor = Acceptor}};
        {error, Reason} ->
            {stop, {http_listen_failed, Port, Reason}}
    end.

handle_call(port, _From, #state{port = Port} = State) ->
    {reply, Port, State};
handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, #state{lsock = LSock}) ->
    safe_close(LSock),
    ok.

%%%===================================================================
%%% Acceptor & HTTP/1.1 Connection Loop
%%%===================================================================

accept_loop(LSock) ->
    case gen_tcp:accept(LSock) of
        {ok, Sock} ->
            ConnPid = spawn(fun() -> conn_init(Sock) end),
            case gen_tcp:controlling_process(Sock, ConnPid) of
                ok ->
                    ConnPid ! {socket_ready, Sock};
                {error, _} ->
                    safe_close(Sock)
            end,
            accept_loop(LSock);
        {error, closed} ->
            ok;
        {error, _} ->
            timer:sleep(50),
            accept_loop(LSock)
    end.

conn_init(Sock) ->
    receive
        {socket_ready, Sock} ->
            conn_loop(Sock, <<>>)
    after 5000 ->
        safe_close(Sock)
    end.

conn_loop(Sock, Buf) ->
    case read_http_request(Sock, Buf) of
        {ok, #{method := Method} = Req, RestBuf} ->
            case handle_http_request(Sock, Req) of
                sse_done ->
                    safe_close(Sock);
                {reply, Status, ExtraHeaders, Body} ->
                    KeepAlive = should_keep_alive(Req),
                    case send_http_response(Sock, Method, Status, ExtraHeaders, Body, KeepAlive) of
                        ok when KeepAlive ->
                            conn_loop(Sock, RestBuf);
                        _ ->
                            safe_close(Sock)
                    end
            end;
        {error, bad_request} ->
            _ = send_json_response(Sock, 400, #{
                <<"ok">> => false,
                <<"error">> => #{<<"code">> => <<"bad_request">>, <<"message">> => <<"Malformed HTTP request">>}
            }, false),
            safe_close(Sock);
        {error, payload_too_large} ->
            _ = send_json_response(Sock, 413, #{
                <<"ok">> => false,
                <<"error">> => #{<<"code">> => <<"payload_too_large">>, <<"message">> => <<"Request body exceeds 16 MiB limit">>}
            }, false),
            safe_close(Sock);
        {error, _Reason} ->
            safe_close(Sock)
    end.

%%%===================================================================
%%% Routing & Auth Checks
%%%===================================================================

handle_http_request(Sock, #{method := Method, path := RawPath, query := Query, headers := Headers, body := Body}) ->
    Segments = split_path(RawPath),
    case {Method, Segments} of
        {<<"GET">>, [<<"healthz">>]} ->
            json_reply(200, #{
                <<"ok">> => true,
                <<"node">> => workerd_rpc_config:node_bin(),
                <<"otp_release">> => workerd_rpc_config:otp_release()
            });
        {_, [<<"rpc">>, <<"v1">>, <<"federation">> | FedRest]} ->
            case check_federation_request_auth(Headers) of
                ok ->
                    route_federation(Method, FedRest, Query, Body);
                {error, unauthorized} ->
                    json_reply(401, #{
                        <<"ok">> => false,
                        <<"error">> => #{
                            <<"code">> => <<"unauthorized">>,
                            <<"message">> => <<"Invalid or missing federation token">>
                        }
                    })
            end;
        _ ->
            AuthToken = extract_auth_token(Headers, Query),
            case workerd_rpc_config:check_auth(AuthToken) of
                {error, unauthorized} ->
                    json_reply(401, #{
                        <<"ok">> => false,
                        <<"error">> => #{
                            <<"code">> => <<"unauthorized">>,
                            <<"message">> => <<"Invalid or missing auth token">>
                        }
                    });
                ok ->
                    route_authenticated(Sock, Method, Segments, Query, Headers, Body, AuthToken)
            end
    end.

%%%===================================================================
%%% Federation HTTP Routes (/rpc/v1/federation/*)
%%%===================================================================

route_federation(<<"GET">>, [<<"status">>], _Query, _Body) ->
    Status = workerd_rpc_federation:status(),
    json_reply(200, Status#{<<"ok">> => true});

route_federation(<<"GET">>, [<<"lag">>], _Query, _Body) ->
    Lag = workerd_rpc_federation:lag_matrix(),
    json_reply(200, Lag#{<<"ok">> => true});

route_federation(<<"POST">>, [<<"heartbeat">>], _Query, Body) ->
    with_json_object(Body, fun(Map) ->
        json_reply(200, workerd_rpc_leader:handle_heartbeat(Map))
    end);

route_federation(<<"POST">>, [<<"election">>], _Query, Body) ->
    with_json_object(Body, fun(Map) ->
        json_reply(200, workerd_rpc_leader:handle_election(Map))
    end);

route_federation(<<"POST">>, [<<"kv">>, <<"replicate">>], _Query, Body) ->
    with_json_object(Body, fun(Map) ->
        json_reply(200, workerd_rpc_federation:handle_kv_replicate(Map))
    end);

route_federation(<<"POST">>, [<<"kv">>, <<"sync">>], _Query, Body) ->
    with_json_object(Body, fun(Map) ->
        json_reply(200, workerd_rpc_federation:handle_kv_sync(Map))
    end);

route_federation(<<"GET">>, [<<"kv">>, <<"digest">>], _Query, _Body) ->
    json_reply(200, #{<<"ok">> => true, <<"digest">> => workerd_rpc_registry:kv_digest()});

route_federation(<<"POST">>, [<<"versions">>, <<"replicate">>], _Query, Body) ->
    with_json_object(Body, fun(Map) ->
        json_reply(200, workerd_rpc_federation:handle_versions_replicate(Map))
    end);

route_federation(<<"POST">>, [<<"versions">>, <<"sync">>], _Query, Body) ->
    with_json_object(Body, fun(Map) ->
        json_reply(200, workerd_rpc_federation:handle_versions_sync(Map))
    end);

route_federation(<<"POST">>, [<<"routing">>, <<"replicate">>], _Query, Body) ->
    with_json_object(Body, fun(Map) ->
        json_reply(200, workerd_rpc_federation:handle_routing_replicate(Map))
    end);

route_federation(<<"POST">>, [<<"routing">>, <<"sync">>], _Query, Body) ->
    with_json_object(Body, fun(Map) ->
        json_reply(200, workerd_rpc_federation:handle_routing_sync(Map))
    end);

route_federation(_, _, _Query, _Body) ->
    json_reply(404, #{
        <<"ok">> => false,
        <<"error">> => #{<<"code">> => <<"not_found">>, <<"message">> => <<"Federation endpoint not found">>}
    }).

%%%===================================================================
%%% Authenticated Control & Data Plane Routes
%%%===================================================================

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"cluster">>], _Query, _Headers, _Body, _Auth) ->
    Status = workerd_rpc_dispatch:cluster_status(),
    json_reply(200, Status#{<<"ok">> => true});

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"pop">>, <<"status">>], _Query, _Headers, _Body, _Auth) ->
    Status = workerd_rpc_federation:status(),
    json_reply(200, Status#{<<"ok">> => true});

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"pop">>, <<"lag">>], _Query, _Headers, _Body, _Auth) ->
    Lag = workerd_rpc_federation:lag_matrix(),
    json_reply(200, Lag#{<<"ok">> => true});

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"storage">>, <<"backends">>], _Query, _Headers, _Body, _Auth) ->
    json_reply(200, #{<<"ok">> => true, <<"storage_backends">> => workerd_rpc_config:storage_backends()});

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"call">>], _Query, _Headers, Body, Auth) ->
    with_json_object(Body, fun(ReqMap) ->
        json_reply(200, workerd_rpc_dispatch:handle_request(ReqMap, Auth))
    end);

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"binding">>, <<"invoke">>], _Query, Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map0) ->
        Params = enrich_binding_params(Map0, Headers),
        case workerd_rpc_bindings:invoke(Params) of
            {ok, Result} ->
                json_reply(200, #{<<"ok">> => true, <<"result">> => Result});
            {error, Code, Msg} ->
                json_reply(200, #{
                    <<"ok">> => false,
                    <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}
                })
        end
    end);

%% --- Phase 6: 26-Binding Native Plugin Catalog & Dispatch ---

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"bindings">>, <<"catalog">>], Query, _Headers, _Body, _Auth) ->
    Catalog = workerd_native_bindings:catalog(Query),
    EnabledCount = length([E || E <- Catalog, maps:get(<<"enabled">>, E, false) =:= true]),
    json_reply(200, #{
        <<"ok">> => true,
        <<"bindings">> => Catalog,
        <<"total_count">> => length(Catalog),
        <<"enabled_count">> => EnabledCount
    });

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"native">>, <<"catalog">>], Query, _Headers, _Body, _Auth) ->
    Catalog = workerd_native_bindings:catalog(Query),
    EnabledCount = length([E || E <- Catalog, maps:get(<<"enabled">>, E, false) =:= true]),
    json_reply(200, #{
        <<"ok">> => true,
        <<"bindings">> => Catalog,
        <<"total_count">> => length(Catalog),
        <<"enabled_count">> => EnabledCount
    });

route_authenticated(_Sock, Method, [<<"rpc">>, <<"v1">>, <<"native">>, Key | SubPath], Query, Headers, Body, _Auth) ->
    Meta = #{
        <<"worker">> => maps:get(<<"x-worker-name">>, Headers, <<"unknown">>),
        <<"namespace">> => maps:get(<<"x-worker-namespace">>, Headers, <<"default">>),
        <<"binding_name">> => maps:get(<<"x-binding-name">>, Headers, Key),
        <<"query">> => Query,
        <<"headers">> => Headers
    },
    workerd_native_bindings:handle_http(Key, Method, SubPath, Headers, Body, Meta);

%% --- Phase 6: Custom Domains, Custom Routes & Route Matching ---

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"route">>, <<"match">>], Query, _Headers, _Body, _Auth) ->
    Host = maps:get(<<"host">>, Query, maps:get(<<"hostname">>, Query, <<>>)),
    Path = maps:get(<<"path">>, Query, <<"/">>),
    Res = workerd_rpc_registry:route_match(Host, Path, Query),
    json_reply(200, Res#{<<"ok">> => true});

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"domains">>], Query, _Headers, _Body, _Auth) ->
    Worker = maps:get(<<"worker">>, Query, maps:get(<<"worker_name">>, Query, <<>>)),
    json_reply(200, #{<<"ok">> => true, <<"domains">> => workerd_rpc_registry:domain_list(Worker)});

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"domains">>], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        case workerd_rpc_registry:domain_upsert(Map) of
            {ok, Domain} ->
                json_reply(200, #{<<"ok">> => true, <<"domain">> => Domain});
            {error, <<"domain_conflict">> = Code, Msg} ->
                json_reply(409, #{<<"ok">> => false, <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}});
            {error, Code, Msg} ->
                json_reply(400, #{<<"ok">> => false, <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}})
        end
    end);

route_authenticated(_Sock, <<"DELETE">>, [<<"rpc">>, <<"v1">>, <<"domains">>, Hostname], Query, _Headers, _Body, _Auth) ->
    Worker = maps:get(<<"worker">>, Query, maps:get(<<"worker_name">>, Query, <<>>)),
    {ok, Deleted} = workerd_rpc_registry:domain_delete(Worker, Hostname),
    json_reply(200, #{<<"ok">> => true, <<"deleted">> => Deleted});

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"route-patterns">>], Query, _Headers, _Body, _Auth) ->
    Worker = maps:get(<<"worker">>, Query, maps:get(<<"worker_name">>, Query, <<>>)),
    json_reply(200, #{<<"ok">> => true, <<"routes">> => workerd_rpc_registry:route_pattern_list(Worker)});

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"route-patterns">>], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        case workerd_rpc_registry:route_pattern_upsert(Map) of
            {ok, Route} ->
                json_reply(200, #{<<"ok">> => true, <<"route">> => Route});
            {error, Code, Msg} ->
                json_reply(400, #{<<"ok">> => false, <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}})
        end
    end);

route_authenticated(_Sock, <<"DELETE">>, [<<"rpc">>, <<"v1">>, <<"route-patterns">>, Id], _Query, _Headers, _Body, _Auth) ->
    {ok, Deleted} = workerd_rpc_registry:route_pattern_delete(#{<<"id">> => Id}),
    json_reply(200, #{<<"ok">> => true, <<"deleted">> => Deleted});

%% --- Phase 6: Isolate Concurrency Scaling & Live Metrics ---

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"scaling">>, Worker], _Query, _Headers, _Body, _Auth) ->
    {ok, Status} = workerd_rpc_autoscaler:status(Worker),
    json_reply(200, Status#{<<"ok">> => true});

route_authenticated(_Sock, <<"PUT">>, [<<"rpc">>, <<"v1">>, <<"scaling">>, Worker], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        PolicyParams = case maps:get(<<"policy">>, Map, undefined) of
            P when is_map(P) -> maps:merge(Map, P);
            _ -> Map
        end,
        {ok, Res} = workerd_rpc_autoscaler:set_policy(Worker, PolicyParams),
        json_reply(200, Res#{<<"ok">> => true})
    end);

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"scaling">>, Worker, <<"record">>], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        {ok, Status} = workerd_rpc_autoscaler:record_request(Worker, Map),
        json_reply(200, Status#{<<"ok">> => true})
    end);

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"metrics">>, Worker], _Query, _Headers, _Body, _Auth) ->
    {ok, Metrics} = workerd_rpc_autoscaler:get_metrics(Worker),
    json_reply(200, Metrics#{<<"ok">> => true});

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"metrics">>, Worker], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        {ok, Metrics} = workerd_rpc_autoscaler:report_metrics(Worker, Map),
        json_reply(200, Metrics#{<<"ok">> => true})
    end);

%% --- Tail Ingestion, History & SSE ---

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"tail">>], _Query, Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        Worker = maps:get(<<"worker">>, Map, maps:get(<<"x-worker-name">>, Headers, <<>>)),
        Ns = maps:get(<<"namespace">>, Map, <<"default">>),
        Events = normalize_events_list(maps:get(<<"events">>, Map, [])),
        case Worker of
            <<>> ->
                json_reply(400, #{<<"ok">> => false, <<"error">> => #{<<"code">> => <<"invalid_params">>, <<"message">> => <<"worker is required">>}});
            _ ->
                {ok, Accepted, Subs} = workerd_rpc_tail:publish(Worker, Ns, Events),
                json_reply(200, #{<<"ok">> => true, <<"accepted">> => Accepted, <<"subscribers">> => Subs})
        end
    end);

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"tail">>, Worker], _Query, _Headers, Body, _Auth) ->
    case workerd_rpc_config:json_decode(Body) of
        {ok, #{<<"events">> := Events} = Map} ->
            Ns = maps:get(<<"namespace">>, Map, <<"default">>),
            {ok, Accepted, Subs} = workerd_rpc_tail:publish(Worker, Ns, normalize_events_list(Events)),
            json_reply(200, #{<<"ok">> => true, <<"accepted">> => Accepted, <<"subscribers">> => Subs});
        {ok, Events} when is_list(Events) ->
            {ok, Accepted, Subs} = workerd_rpc_tail:publish(Worker, <<"default">>, Events),
            json_reply(200, #{<<"ok">> => true, <<"accepted">> => Accepted, <<"subscribers">> => Subs});
        {ok, SingleMap} when is_map(SingleMap) ->
            Ns = maps:get(<<"namespace">>, SingleMap, <<"default">>),
            {ok, Accepted, Subs} = workerd_rpc_tail:publish(Worker, Ns, [SingleMap]),
            json_reply(200, #{<<"ok">> => true, <<"accepted">> => Accepted, <<"subscribers">> => Subs});
        _ ->
            json_reply(400, #{<<"ok">> => false, <<"error">> => #{<<"code">> => <<"invalid_json">>, <<"message">> => <<"Invalid tail payload">>}})
    end;

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"tail">>, <<"history">>, Worker], Query, _Headers, _Body, _Auth) ->
    Limit = maps:get(<<"limit">>, Query, 50),
    Events = workerd_rpc_tail:history(Worker, Limit),
    json_reply(200, #{<<"ok">> => true, <<"events">> => Events});

route_authenticated(Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"tail">>, <<"stream">>, Worker], _Query, _Headers, _Body, _Auth) ->
    handle_sse_stream(Sock, Worker);

route_authenticated(Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"tail">>, Worker, <<"stream">>], _Query, _Headers, _Body, _Auth) ->
    handle_sse_stream(Sock, Worker);

%% --- KV Endpoints ---

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"kv">>, Ns, <<"keys">>], Query, _Headers, _Body, _Auth) ->
    handle_kv_list(Ns, Query);

route_authenticated(_Sock, Method, [<<"rpc">>, <<"v1">>, <<"kv">>, Ns, <<"values">> | KeyParts], Query, _Headers, Body, _Auth)
    when KeyParts =/= []
->
    handle_kv_key(Method, Ns, join_segments(KeyParts), Query, Body);

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"kv">>], Query, Headers, _Body, _Auth) ->
    handle_kv_list(kv_namespace_from_headers(Headers), Query);

route_authenticated(_Sock, Method, [<<"rpc">>, <<"v1">>, <<"kv">> | KeyParts], Query, Headers, Body, _Auth)
    when KeyParts =/= []
->
    handle_kv_key(Method, kv_namespace_from_headers(Headers), join_segments(KeyParts), Query, Body);

%% --- Durable Objects Endpoints ---

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"do">>, Ns, ObjId, <<"storage">>, <<"get">>], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        case maps:get(<<"keys">>, Map, undefined) of
            Keys when is_list(Keys) ->
                {ok, Vals} = workerd_rpc_do:storage_get(Ns, ObjId, Keys),
                json_reply(200, #{<<"ok">> => true, <<"values">> => Vals});
            _ ->
                case maps:get(<<"key">>, Map, <<>>) of
                    KeyList when is_list(KeyList) ->
                        {ok, Vals} = workerd_rpc_do:storage_get(Ns, ObjId, KeyList),
                        json_reply(200, #{<<"ok">> => true, <<"values">> => Vals});
                    RawKey ->
                        Key = workerd_rpc_config:to_binary(RawKey),
                        case workerd_rpc_do:storage_get(Ns, ObjId, Key) of
                            {ok, Val} -> json_reply(200, #{<<"ok">> => true, <<"found">> => true, <<"value">> => Val});
                            {error, not_found} -> json_reply(200, #{<<"ok">> => true, <<"found">> => false, <<"value">> => null})
                        end
                end
        end
    end);

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"do">>, Ns, ObjId, <<"storage">>, <<"put">>], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        Entries = case maps:get(<<"entries">>, Map, undefined) of
            M when is_map(M) -> M;
            _ ->
                case maps:get(<<"key">>, Map, <<>>) of
                    KeyMap when is_map(KeyMap) -> KeyMap;
                    SingleKey -> #{SingleKey => maps:get(<<"value">>, Map, null)}
                end
        end,
        ok = workerd_rpc_do:storage_put(Ns, ObjId, Entries),
        json_reply(200, #{<<"ok">> => true})
    end);

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"do">>, Ns, ObjId, <<"storage">>, <<"delete">>], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        case maps:get(<<"all">>, Map, false) of
            true ->
                {ok, N} = workerd_rpc_do:storage_delete_all(Ns, ObjId),
                json_reply(200, #{<<"ok">> => true, <<"deleted">> => N});
            _ ->
                Keys = case maps:get(<<"keys">>, Map, undefined) of
                    L when is_list(L) -> L;
                    _ ->
                        case maps:get(<<"key">>, Map, <<>>) of
                            KL when is_list(KL) -> KL;
                            K -> [K]
                        end
                end,
                {ok, N} = workerd_rpc_do:storage_delete(Ns, ObjId, Keys),
                json_reply(200, #{<<"ok">> => true, <<"deleted">> => N})
        end
    end);

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"do">>, Ns, ObjId, <<"storage">>, <<"list">>], _Query, _Headers, Body, _Auth) ->
    Opts = case Body of
        <<>> -> #{};
        _ -> case workerd_rpc_config:json_decode(Body) of {ok, M} when is_map(M) -> M; _ -> #{} end
    end,
    {ok, Entries} = workerd_rpc_do:storage_list(Ns, ObjId, Opts),
    json_reply(200, #{<<"ok">> => true, <<"entries">> => Entries});

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"do">>, Ns, ObjId, <<"storage">>, <<"transaction">>], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        Ops = maps:get(<<"ops">>, Map, []),
        {ok, Res} = workerd_rpc_do:storage_transaction(Ns, ObjId, Ops),
        json_reply(200, #{<<"ok">> => true, <<"results">> => Res})
    end);

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"do">>, Ns, ObjId, <<"storage">>, <<"alarm">>], _Query, _Headers, _Body, _Auth) ->
    {ok, Sched} = workerd_rpc_do:alarm_get(Ns, ObjId),
    json_reply(200, #{<<"ok">> => true, <<"scheduled_ms">> => Sched});

route_authenticated(_Sock, <<"DELETE">>, [<<"rpc">>, <<"v1">>, <<"do">>, Ns, ObjId, <<"storage">>, <<"alarm">>], _Query, _Headers, _Body, _Auth) ->
    ok = workerd_rpc_do:alarm_delete(Ns, ObjId),
    json_reply(200, #{<<"ok">> => true, <<"deleted">> => true});

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"do">>, Ns, ObjId, <<"storage">>, <<"alarm">>], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        case maps:get(<<"action">>, Map, <<"set">>) of
            <<"get">> ->
                {ok, Sched} = workerd_rpc_do:alarm_get(Ns, ObjId),
                json_reply(200, #{<<"ok">> => true, <<"scheduled_ms">> => Sched});
            <<"delete">> ->
                ok = workerd_rpc_do:alarm_delete(Ns, ObjId),
                json_reply(200, #{<<"ok">> => true, <<"deleted">> => true});
            _ ->
                Sched = maps:get(<<"scheduled_ms">>, Map,
                            maps:get(<<"scheduled_time_ms">>, Map,
                                maps:get(<<"scheduledTime">>, Map, erlang:system_time(millisecond)))),
                Target = maps:get(<<"target_url">>, Map, <<>>),
                ok = workerd_rpc_do:alarm_set(Ns, ObjId, Sched, Target),
                json_reply(200, #{<<"ok">> => true, <<"scheduled_ms">> => Sched})
        end
    end);

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"do">>, Ns, ObjId, <<"lock">>], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        case maps:get(<<"action">>, Map, <<"acquire">>) of
            <<"release">> ->
                {ok, Rel} = workerd_rpc_do:lock_release(Ns, ObjId, maps:get(<<"token">>, Map, <<>>)),
                json_reply(200, #{<<"ok">> => true, <<"released">> => Rel});
            _ ->
                Owner = maps:get(<<"owner">>, Map, workerd_rpc_config:node_bin()),
                Ttl = maps:get(<<"ttl_ms">>, Map, 10000),
                case workerd_rpc_do:lock_acquire(Ns, ObjId, Owner, Ttl) of
                    {ok, Res} -> json_reply(200, Res#{<<"ok">> => true});
                    {error, locked, CurOwner, Exp} ->
                        json_reply(409, #{<<"ok">> => false, <<"acquired">> => false, <<"owner">> => CurOwner, <<"expires_at_ms">> => Exp})
                end
        end
    end);

route_authenticated(_Sock, Method, [<<"rpc">>, <<"v1">>, <<"do">>, Ns, ObjId, <<"fetch">>], _Query, _Headers, Body, _Auth) ->
    ReqMap0 = case workerd_rpc_config:json_decode(Body) of {ok, M} when is_map(M) -> M; _ -> #{} end,
    ReqMap = case maps:is_key(<<"method">>, ReqMap0) of
        true -> ReqMap0;
        false -> ReqMap0#{<<"method">> => Method}
    end,
    case workerd_rpc_do:fetch_proxy(Ns, ObjId, ReqMap) of
        {ok, Res} -> json_reply(200, #{<<"ok">> => true, <<"result">> => Res});
        {error, Code, Msg} -> json_reply(502, #{<<"ok">> => false, <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}})
    end;

%% --- R2 Object Storage Endpoints ---

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"r2">>, <<"buckets">>], _Query, _Headers, _Body, _Auth) ->
    json_reply(200, #{<<"ok">> => true, <<"buckets">> => workerd_rpc_r2:bucket_list()});

route_authenticated(_Sock, <<"PUT">>, [<<"rpc">>, <<"v1">>, <<"r2">>, <<"buckets">>, Bucket], _Query, _Headers, _Body, _Auth) ->
    {ok, Meta} = workerd_rpc_r2:bucket_create(Bucket),
    json_reply(200, #{<<"ok">> => true, <<"bucket">> => Meta});

route_authenticated(_Sock, <<"DELETE">>, [<<"rpc">>, <<"v1">>, <<"r2">>, <<"buckets">>, Bucket], _Query, _Headers, _Body, _Auth) ->
    ok = workerd_rpc_r2:bucket_delete(Bucket),
    json_reply(200, #{<<"ok">> => true, <<"deleted">> => true});

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"r2">>, Bucket, <<"backing">>], _Query, _Headers, _Body, _Auth) ->
    case workerd_rpc_r2:get_backing(Bucket) of
        {ok, Backing} -> json_reply(200, #{<<"ok">> => true, <<"backing">> => Backing});
        {error, Code, Msg} -> json_reply(412, #{<<"ok">> => false, <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}})
    end;

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"r2">>, Bucket, <<"backing">>], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        {ok, Res} = workerd_rpc_r2:configure_bucket(Bucket, Map),
        json_reply(200, Res#{<<"ok">> => true})
    end);

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"r2">>, Bucket, <<"objects">>], Query, _Headers, _Body, _Auth) ->
    case workerd_rpc_r2:list_objects(Bucket, Query) of
        {ok, Res} -> json_reply(200, Res#{<<"ok">> => true});
        {error, Code, Msg} -> json_reply(412, #{<<"ok">> => false, <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}})
    end;

route_authenticated(_Sock, Method, [<<"rpc">>, <<"v1">>, <<"r2">>, Bucket, <<"objects">> | KeyParts], _Query, Headers, Body, _Auth)
    when KeyParts =/= []
->
    Key = join_segments(KeyParts),
    handle_r2_object(Method, Bucket, Key, Headers, Body);

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"r2">>, Bucket, <<"multipart">> | KeyParts], _Query, Headers, _Body, _Auth)
    when KeyParts =/= []
->
    Opts = extract_r2_opts_from_headers(Headers),
    case workerd_rpc_r2:create_multipart_upload(Bucket, join_segments(KeyParts), Opts) of
        {ok, Res} -> json_reply(200, Res#{<<"ok">> => true});
        {error, Code, Msg} -> json_reply(412, #{<<"ok">> => false, <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}})
    end;

route_authenticated(_Sock, <<"PUT">>, [<<"rpc">>, <<"v1">>, <<"r2">>, _Bucket, <<"multipart-upload">>, UploadId, PartNum], _Query, _Headers, Body, _Auth) ->
    case workerd_rpc_r2:upload_part(UploadId, PartNum, Body) of
        {ok, Res} -> json_reply(200, Res#{<<"ok">> => true});
        {error, not_found} -> json_reply(404, #{<<"ok">> => false, <<"error">> => #{<<"code">> => <<"not_found">>, <<"message">> => <<"Upload not found">>}})
    end;

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"r2">>, _Bucket, <<"multipart-upload">>, UploadId, <<"complete">>], _Query, _Headers, Body, _Auth) ->
    Parts = case workerd_rpc_config:json_decode(Body) of
        {ok, #{<<"parts">> := L}} when is_list(L) -> L;
        _ -> []
    end,
    case workerd_rpc_r2:complete_multipart_upload(UploadId, Parts) of
        {ok, Meta} -> json_reply(200, Meta#{<<"ok">> => true});
        {error, not_found} -> json_reply(404, #{<<"ok">> => false, <<"error">> => #{<<"code">> => <<"not_found">>, <<"message">> => <<"Upload not found">>}})
    end;

route_authenticated(_Sock, <<"DELETE">>, [<<"rpc">>, <<"v1">>, <<"r2">>, _Bucket, <<"multipart-upload">>, UploadId], _Query, _Headers, _Body, _Auth) ->
    ok = workerd_rpc_r2:abort_multipart_upload(UploadId),
    json_reply(200, #{<<"ok">> => true, <<"aborted">> => true});

%% --- D1 SQL Database Endpoints ---

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"d1">>, <<"databases">>], _Query, _Headers, _Body, _Auth) ->
    json_reply(200, #{<<"ok">> => true, <<"databases">> => workerd_rpc_d1:db_list()});

route_authenticated(_Sock, <<"PUT">>, [<<"rpc">>, <<"v1">>, <<"d1">>, <<"databases">>, Db], _Query, _Headers, _Body, _Auth) ->
    {ok, Meta} = workerd_rpc_d1:db_create(Db),
    json_reply(200, #{<<"ok">> => true, <<"database">> => Meta});

route_authenticated(_Sock, <<"DELETE">>, [<<"rpc">>, <<"v1">>, <<"d1">>, <<"databases">>, Db], _Query, _Headers, _Body, _Auth) ->
    ok = workerd_rpc_d1:db_delete(Db),
    json_reply(200, #{<<"ok">> => true, <<"deleted">> => true});

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"d1">>, Db, <<"query">>], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        Sql = maps:get(<<"sql">>, Map, <<>>),
        Params = case maps:get(<<"params">>, Map, []) of L when is_list(L) -> L; _ -> [] end,
        case workerd_rpc_d1:query(Db, Sql, Params) of
            {ok, Res} -> json_reply(200, Res);
            {error, Code, Msg} -> json_reply(400, #{<<"success">> => false, <<"error">> => Msg, <<"code">> => Code})
        end
    end);

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"d1">>, Db, <<"batch">>], _Query, _Headers, Body, _Auth) ->
    case workerd_rpc_config:json_decode(Body) of
        {ok, #{<<"statements">> := Stmts}} when is_list(Stmts) ->
            handle_d1_batch_reply(Db, Stmts);
        {ok, Stmts} when is_list(Stmts) ->
            handle_d1_batch_reply(Db, Stmts);
        _ ->
            json_reply(400, #{<<"success">> => false, <<"error">> => <<"Expected statements array">>})
    end;

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"d1">>, Db, <<"exec">>], _Query, _Headers, Body, _Auth) ->
    Sql = case workerd_rpc_config:json_decode(Body) of
        {ok, #{<<"sql">> := S}} -> S;
        _ -> Body
    end,
    case workerd_rpc_d1:exec(Db, Sql) of
        {ok, Res} -> json_reply(200, Res#{<<"success">> => true});
        {error, Code, Msg} -> json_reply(400, #{<<"success">> => false, <<"error">> => Msg, <<"code">> => Code})
    end;

%% --- Queue Endpoints ---

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"queue">>, <<"message">>], _Query, Headers, Body, _Auth) ->
    QueueName = maps:get(<<"x-queue-name">>, Headers, <<"default">>),
    handle_queue_single(QueueName, Headers, Body);

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"queue">>, <<"batch">>], _Query, Headers, Body, _Auth) ->
    QueueName = maps:get(<<"x-queue-name">>, Headers, <<"default">>),
    handle_queue_batch(QueueName, Headers, Body);

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"queue">>, QueueName, <<"messages">>], _Query, Headers, Body, _Auth) ->
    handle_queue_single_or_batch(QueueName, Headers, Body);

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"queue">>, QueueName, <<"messages">>], Query, _Headers, _Body, _Auth) ->
    Limit = maps:get(<<"limit">>, Query, 100),
    Msgs = workerd_rpc_registry:queue_list(QueueName, Limit),
    json_reply(200, #{<<"ok">> => true, <<"messages">> => Msgs});

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"queue">>, QueueName, <<"stats">>], _Query, _Headers, _Body, _Auth) ->
    json_reply(200, (workerd_rpc_queue:stats(QueueName))#{<<"ok">> => true});

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"queue">>, QueueName, <<"consumers">>], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        {ok, Consumer} = workerd_rpc_queue:register_consumer(QueueName, Map),
        json_reply(200, #{<<"ok">> => true, <<"consumer">> => Consumer})
    end);

%% --- Analytics Engine, RateLimit, Hyperdrive, Assets, Cron ---

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"analytics">>, Dataset, <<"write">>], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        {ok, Res} = workerd_rpc_analytics:write_data_point(Dataset, Map),
        json_reply(200, Res#{<<"ok">> => true})
    end);

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"analytics">>, Dataset, <<"query">>], Query, _Headers, _Body, _Auth) ->
    {ok, Res} = workerd_rpc_analytics:query(Dataset, Query),
    json_reply(200, Res#{<<"ok">> => true});

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"ratelimit">>, Ns, <<"check">>], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        Key = maps:get(<<"key">>, Map, <<"default">>),
        Limit = maps:get(<<"limit">>, Map, 60),
        Period = maps:get(<<"period">>, Map, 60),
        {ok, Res} = workerd_rpc_ratelimit:check(Ns, Key, Limit, Period),
        json_reply(200, #{<<"ok">> => true, <<"result">> => Res})
    end);

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"hyperdrive">>], _Query, _Headers, _Body, _Auth) ->
    json_reply(200, #{<<"ok">> => true, <<"hyperdrives">> => workerd_rpc_hyperdrive:list()});

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"hyperdrive">>, Id], _Query, _Headers, _Body, _Auth) ->
    case workerd_rpc_hyperdrive:get(Id) of
        {ok, Cfg} -> json_reply(200, #{<<"ok">> => true, <<"hyperdrive">> => Cfg});
        {error, not_found} -> json_reply(404, #{<<"ok">> => false, <<"error">> => #{<<"code">> => <<"not_found">>, <<"message">> => <<"Hyperdrive config not found">>}})
    end;

route_authenticated(_Sock, <<"PUT">>, [<<"rpc">>, <<"v1">>, <<"hyperdrive">>, Id], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        {ok, Cfg} = workerd_rpc_hyperdrive:upsert(Id, Map),
        json_reply(200, #{<<"ok">> => true, <<"hyperdrive">> => Cfg})
    end);

route_authenticated(_Sock, <<"DELETE">>, [<<"rpc">>, <<"v1">>, <<"hyperdrive">>, Id], _Query, _Headers, _Body, _Auth) ->
    ok = workerd_rpc_hyperdrive:delete(Id),
    json_reply(200, #{<<"ok">> => true, <<"deleted">> => true});

route_authenticated(_Sock, <<"PUT">>, [<<"rpc">>, <<"v1">>, <<"assets">>, Worker | PathParts], _Query, Headers, Body, _Auth) ->
    CT = maps:get(<<"content-type">>, Headers, <<"application/octet-stream">>),
    ok = workerd_rpc_registry:asset_put(Worker, join_segments(PathParts), Body, CT),
    json_reply(200, #{<<"ok">> => true});

route_authenticated(_Sock, Method, [<<"rpc">>, <<"v1">>, <<"assets">>, Worker | PathParts], _Query, _Headers, _Body, _Auth)
    when Method =:= <<"GET">>; Method =:= <<"HEAD">>
->
    AssetLookup = case workerd_rpc_registry:asset_get(Worker, join_segments(PathParts)) of
        {ok, _, _} = Found ->
            Found;
        {error, not_found} when PathParts =:= [] ->
            workerd_rpc_registry:asset_get(Worker, <<"index.html">>);
        Err ->
            Err
    end,
    case AssetLookup of
        {ok, AssetBody, CT} ->
            {reply, 200, [{<<"Content-Type">>, CT}], AssetBody};
        {error, not_found} ->
            json_reply(404, #{<<"ok">> => false, <<"error">> => #{<<"code">> => <<"not_found">>, <<"message">> => <<"Asset not found">>}})
    end;

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"cron">>], _Query, _Headers, _Body, _Auth) ->
    json_reply(200, #{<<"ok">> => true, <<"schedules">> => workerd_rpc_cron:list()});

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"cron">>, Worker], _Query, _Headers, Body, _Auth) ->
    with_json_object(Body, fun(Map) ->
        Ns = maps:get(<<"namespace">>, Map, <<"default">>),
        Crons = maps:get(<<"crons">>, Map, []),
        Target = maps:get(<<"target_url">>, Map, <<>>),
        {ok, Spec} = workerd_rpc_cron:upsert(Worker, Ns, Crons, Target),
        json_reply(200, #{<<"ok">> => true, <<"schedule">> => Spec})
    end);

route_authenticated(_Sock, <<"DELETE">>, [<<"rpc">>, <<"v1">>, <<"cron">>, Worker], _Query, _Headers, _Body, _Auth) ->
    ok = workerd_rpc_cron:delete(Worker),
    json_reply(200, #{<<"ok">> => true, <<"deleted">> => true});

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"cron">>, Worker, <<"trigger">>], _Query, _Headers, Body, _Auth) ->
    Cron = case workerd_rpc_config:json_decode(Body) of
        {ok, #{<<"cron">> := C}} -> C;
        _ -> <<"* * * * *">>
    end,
    {ok, Res} = workerd_rpc_cron:trigger(Worker, Cron),
    json_reply(200, Res#{<<"ok">> => true});

%% --- Direct workerd ExternalServer KV & Queue Root Paths (per docs/PROTOCOL.md §4) ---

route_authenticated(_Sock, Method, Segments, Query, Headers, Body, _Auth) ->
    HasKvHeader = maps:is_key(<<"x-kv-namespace">>, Headers) orelse
                  maps:is_key(<<"x-workerd-binding-namespace">>, Headers),
    HasQueueHeader = maps:is_key(<<"x-queue-name">>, Headers),
    case {HasQueueHeader, HasKvHeader, Method, Segments} of
        {true, _, <<"POST">>, [<<"message">>]} ->
            handle_queue_single(maps:get(<<"x-queue-name">>, Headers), Headers, Body);
        {true, _, <<"POST">>, [<<"batch">>]} ->
            handle_queue_batch(maps:get(<<"x-queue-name">>, Headers), Headers, Body);
        {_, true, <<"GET">>, []} ->
            handle_kv_list(kv_namespace_from_headers(Headers), Query);
        {_, true, M, KeyParts} when KeyParts =/= [], (M =:= <<"GET">> orelse M =:= <<"PUT">> orelse M =:= <<"DELETE">>) ->
            handle_kv_key(M, kv_namespace_from_headers(Headers), join_segments(KeyParts), Query, Body);
        _ ->
            json_reply(404, #{
                <<"ok">> => false,
                <<"error">> => #{<<"code">> => <<"not_found">>, <<"message">> => <<"Endpoint not found">>}
            })
    end.

%%%===================================================================
%%% R2, D1, KV, Queue & SSE Helpers
%%%===================================================================

handle_r2_object(<<"GET">>, Bucket, Key, _Headers, _Body) ->
    case workerd_rpc_r2:get_object(Bucket, Key) of
        {ok, #{body := ObjBody} = Obj} ->
            {reply, 200, r2_response_headers(Obj), ObjBody};
        {error, not_found} ->
            json_reply(404, #{<<"ok">> => false, <<"error">> => #{<<"code">> => <<"not_found">>, <<"message">> => <<"R2 object not found">>}});
        {error, Code, Msg} ->
            json_reply(412, #{<<"ok">> => false, <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}})
    end;
handle_r2_object(<<"HEAD">>, Bucket, Key, _Headers, _Body) ->
    case workerd_rpc_r2:head_object(Bucket, Key) of
        {ok, Obj} ->
            {reply, 200, r2_response_headers(Obj), <<>>};
        {error, not_found} ->
            json_reply(404, #{<<"ok">> => false, <<"error">> => #{<<"code">> => <<"not_found">>, <<"message">> => <<"R2 object not found">>}});
        {error, Code, Msg} ->
            json_reply(412, #{<<"ok">> => false, <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}})
    end;
handle_r2_object(<<"PUT">>, Bucket, Key, Headers, Body) ->
    Opts = extract_r2_opts_from_headers(Headers),
    case workerd_rpc_r2:put_object(Bucket, Key, Body, Opts) of
        {ok, Meta} -> json_reply(200, Meta#{<<"ok">> => true});
        {error, Code, Msg} -> json_reply(412, #{<<"ok">> => false, <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}})
    end;
handle_r2_object(<<"DELETE">>, Bucket, Key, _Headers, _Body) ->
    case workerd_rpc_r2:delete_object(Bucket, Key) of
        ok -> json_reply(200, #{<<"ok">> => true, <<"deleted">> => true});
        {error, Code, Msg} -> json_reply(412, #{<<"ok">> => false, <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}})
    end;
handle_r2_object(_, _Bucket, _Key, _Headers, _Body) ->
    json_reply(405, #{<<"ok">> => false, <<"error">> => #{<<"code">> => <<"method_not_allowed">>, <<"message">> => <<"Unsupported R2 HTTP method">>}}).

r2_response_headers(#{etag := Etag, size := Size, http_metadata := HttpMeta, custom_metadata := CustomMeta}) ->
    CT = workerd_rpc_config:to_binary(maps:get(<<"contentType">>, HttpMeta, maps:get(<<"content-type">>, HttpMeta, <<"application/octet-stream">>))),
    Base0 = [
        {<<"Content-Type">>, CT},
        {<<"ETag">>, <<"\"", Etag/binary, "\"">>},
        {<<"X-R2-ETag">>, Etag},
        {<<"X-R2-Size">>, integer_to_binary(Size)}
    ],
    Base1 = case maps:get(<<"cacheControl">>, HttpMeta, maps:get(<<"cache-control">>, HttpMeta, undefined)) of
        undefined -> Base0;
        <<>> -> Base0;
        CC -> Base0 ++ [{<<"Cache-Control">>, workerd_rpc_config:to_binary(CC)}]
    end,
    Base = case map_size(CustomMeta) > 0 of
        true -> Base1 ++ [{<<"X-R2-Custom-Metadata">>, workerd_rpc_config:json_encode(CustomMeta)}];
        false -> Base1
    end,
    CustomHdrs = [
        {<<"X-R2-Meta-", (workerd_rpc_config:to_binary(K))/binary>>, workerd_rpc_config:to_binary(V)}
        || {K, V} <- maps:to_list(CustomMeta)
    ],
    Base ++ CustomHdrs.

extract_r2_opts_from_headers(Headers) ->
    HttpMeta0 = case maps:get(<<"content-type">>, Headers, undefined) of
        undefined -> #{};
        CT -> #{<<"contentType">> => CT}
    end,
    HttpMeta1 = case maps:get(<<"cache-control">>, Headers, undefined) of
        undefined -> HttpMeta0;
        CC -> HttpMeta0#{<<"cacheControl">> => CC}
    end,
    HttpMeta = case maps:get(<<"x-r2-http-metadata">>, Headers, undefined) of
        undefined -> HttpMeta1;
        RawH ->
            case workerd_rpc_config:json_decode(RawH) of
                {ok, M1} when is_map(M1) -> maps:merge(HttpMeta1, M1);
                _ -> HttpMeta1
            end
    end,
    CustomMeta0 = maps:fold(
        fun(K, V, Acc) ->
            case K of
                <<"x-r2-meta-", Rest/binary>> -> Acc#{Rest => V};
                _ -> Acc
            end
        end,
        #{},
        Headers
    ),
    CustomMeta = case maps:get(<<"x-r2-custom-metadata">>, Headers, undefined) of
        undefined -> CustomMeta0;
        RawC ->
            case workerd_rpc_config:json_decode(RawC) of
                {ok, M2} when is_map(M2) -> maps:merge(CustomMeta0, M2);
                _ -> CustomMeta0
            end
    end,
    #{<<"http_metadata">> => HttpMeta, <<"custom_metadata">> => CustomMeta}.

handle_d1_batch_reply(Db, Stmts) ->
    case workerd_rpc_d1:batch(Db, Stmts) of
        {ok, Results} -> json_reply(200, #{<<"success">> => true, <<"results">> => Results});
        {error, Code, Msg} -> json_reply(400, #{<<"success">> => false, <<"error">> => Msg, <<"code">> => Code})
    end.

handle_kv_list(Ns, Query) ->
    #{keys := Keys, list_complete := Complete, cursor := Cursor} = workerd_rpc_registry:kv_list(Ns, Query),
    Base = #{
        <<"keys">> => [#{<<"name">> => K} || K <- Keys],
        <<"list_complete">> => Complete
    },
    Resp = case Cursor of
        undefined -> Base;
        C -> Base#{<<"cursor">> => C}
    end,
    json_reply(200, Resp).

handle_kv_key(<<"GET">>, Ns, Key, _Query, _Body) ->
    case workerd_rpc_registry:kv_get(Ns, Key) of
        {ok, Val} ->
            Raw = case Val of
                B when is_binary(B) -> B;
                Other -> workerd_rpc_config:json_encode(Other)
            end,
            {reply, 200, [{<<"Content-Type">>, <<"application/octet-stream">>}], Raw};
        {error, not_found} ->
            json_reply(404, #{
                <<"ok">> => false,
                <<"error">> => #{<<"code">> => <<"not_found">>, <<"message">> => <<"KV key not found">>}
            })
    end;
handle_kv_key(<<"PUT">>, Ns, Key, Query, Body) ->
    ok = workerd_rpc_registry:kv_put(Ns, Key, Body, Query),
    json_reply(200, #{});
handle_kv_key(<<"DELETE">>, Ns, Key, _Query, _Body) ->
    ok = workerd_rpc_registry:kv_delete(Ns, Key),
    json_reply(200, #{});
handle_kv_key(_, _Ns, _Key, _Query, _Body) ->
    json_reply(405, #{
        <<"ok">> => false,
        <<"error">> => #{<<"code">> => <<"method_not_allowed">>, <<"message">> => <<"Unsupported KV HTTP method">>}
    }).

handle_queue_single(QueueName, Headers, Body) ->
    Msg = #{
        <<"content_type">> => maps:get(<<"content-type">>, Headers, <<"application/octet-stream">>),
        <<"format">> => maps:get(<<"x-msg-fmt">>, Headers, <<"json">>),
        <<"delay_secs">> => workerd_rpc_config:to_integer(maps:get(<<"x-msg-delay-secs">>, Headers, 0), 0),
        <<"payload">> => maybe_decode_json_or_raw(Body)
    },
    {ok, Accepted} = workerd_rpc_queue:enqueue(QueueName, Msg),
    queue_send_reply(QueueName, Accepted, byte_size(Body)).

handle_queue_batch(QueueName, Headers, Body) ->
    Messages = case workerd_rpc_config:json_decode(Body) of
        {ok, #{<<"messages">> := Msgs}} when is_list(Msgs) ->
            Msgs;
        {ok, Msgs} when is_list(Msgs) ->
            Msgs;
        _ ->
            [#{<<"format">> => maps:get(<<"x-msg-fmt">>, Headers, <<"raw">>), <<"payload">> => Body}]
    end,
    {ok, Accepted} = workerd_rpc_queue:enqueue_batch(QueueName, Messages),
    queue_send_reply(QueueName, Accepted, byte_size(Body)).

handle_queue_single_or_batch(QueueName, Headers, Body) ->
    case workerd_rpc_config:json_decode(Body) of
        {ok, #{<<"messages">> := Msgs}} when is_list(Msgs) ->
            {ok, Accepted} = workerd_rpc_queue:enqueue_batch(QueueName, Msgs),
            queue_send_reply(QueueName, Accepted, byte_size(Body));
        {ok, Msgs} when is_list(Msgs) ->
            {ok, Accepted} = workerd_rpc_queue:enqueue_batch(QueueName, Msgs),
            queue_send_reply(QueueName, Accepted, byte_size(Body));
        _ ->
            handle_queue_single(QueueName, Headers, Body)
    end.

%% Matches cloudflare/workerd native Queue SendMetadata expectation (#53)
queue_send_reply(QueueName, Accepted, Bytes) ->
    Stats = workerd_rpc_queue:stats(QueueName),
    Pending = maps:get(<<"pending">>, Stats, Accepted),
    json_reply(200, #{
        <<"ok">> => true,
        <<"accepted">> => Accepted,
        <<"metadata">> => #{
            <<"metrics">> => #{
                <<"backlogCount">> => Pending,
                <<"backlogBytes">> => Bytes,
                <<"oldestMessageTimestamp">> => 0
            }
        }
    }).

handle_sse_stream(Sock, Worker) ->
    ok = workerd_rpc_tail:subscribe(Worker, self()),
    Headers = [
        <<"HTTP/1.1 200 OK\r\n">>,
        <<"Content-Type: text/event-stream\r\n">>,
        <<"Cache-Control: no-cache\r\n">>,
        <<"Connection: keep-alive\r\n">>,
        <<"X-Accel-Buffering: no\r\n">>,
        <<"\r\n">>,
        <<": connected\n\n">>
    ],
    case gen_tcp:send(Sock, Headers) of
        ok ->
            ok = inet:setopts(Sock, [{active, once}]),
            sse_loop(Sock, Worker, workerd_rpc_config:sse_keepalive_ms());
        {error, _} ->
            ok
    end,
    try workerd_rpc_tail:unsubscribe(Worker, self()) catch _:_ -> ok end,
    sse_done.

sse_loop(Sock, Worker, KeepAliveMs) ->
    receive
        {tail_event, _W, Event} ->
            Json = workerd_rpc_config:json_encode(Event),
            Chunk = [<<"event: tail\ndata: ">>, Json, <<"\n\n">>],
            case gen_tcp:send(Sock, Chunk) of
                ok -> sse_loop(Sock, Worker, KeepAliveMs);
                {error, _} -> ok
            end;
        {tcp, Sock, _Data} ->
            _ = inet:setopts(Sock, [{active, once}]),
            sse_loop(Sock, Worker, KeepAliveMs);
        {tcp_closed, Sock} ->
            ok;
        {tcp_error, Sock, _Reason} ->
            ok
    after KeepAliveMs ->
        case gen_tcp:send(Sock, <<": keepalive\n\n">>) of
            ok -> sse_loop(Sock, Worker, KeepAliveMs);
            {error, _} -> ok
        end
    end.

%%%===================================================================
%%% HTTP/1.1 Parser & Serializer
%%%===================================================================

read_http_request(Sock, Buf) ->
    case read_until(Sock, Buf, <<"\r\n\r\n">>, ?MAX_HEADER_BYTES) of
        {ok, HeaderBlock, RestBuf} ->
            case parse_header_block(HeaderBlock) of
                {ok, Method, Path, Query, Version, Headers} ->
                    case maybe_send_continue(Sock, Headers) of
                        ok ->
                            case read_body(Sock, RestBuf, Headers) of
                                {ok, Body, NextBuf} ->
                                    {ok, #{
                                        method => Method,
                                        path => Path,
                                        query => Query,
                                        version => Version,
                                        headers => Headers,
                                        body => Body
                                    }, NextBuf};
                                Err ->
                                    Err
                            end;
                        Err ->
                            Err
                    end;
                Err ->
                    Err
            end;
        Err ->
            Err
    end.

read_until(Sock, Buf, Delim, MaxLen) ->
    case binary:split(Buf, Delim) of
        [Before, After] ->
            {ok, Before, After};
        [_Incomplete] when byte_size(Buf) >= MaxLen ->
            {error, bad_request};
        [_Incomplete] ->
            case gen_tcp:recv(Sock, 0, ?REQ_TIMEOUT_MS) of
                {ok, Chunk} ->
                    read_until(Sock, <<Buf/binary, Chunk/binary>>, Delim, MaxLen);
                {error, Reason} ->
                    {error, Reason}
            end
    end.

parse_header_block(HeaderBlock) ->
    Lines = binary:split(HeaderBlock, <<"\r\n">>, [global]),
    case Lines of
        [ReqLine | HeaderLines] ->
            case binary:split(ReqLine, <<" ">>, [global]) of
                [Method, RawTarget, Version] ->
                    {Path, Query} = parse_target(RawTarget),
                    Headers = parse_headers(HeaderLines, #{}),
                    {ok, string:uppercase(Method), Path, Query, Version, Headers};
                _ ->
                    {error, bad_request}
            end;
        _ ->
            {error, bad_request}
    end.

parse_target(RawTarget) ->
    case binary:split(RawTarget, <<"?">>) of
        [Path, QueryStr] ->
            {Path, parse_query(QueryStr)};
        [Path] ->
            {Path, #{}}
    end.

parse_query(<<>>) ->
    #{};
parse_query(QueryStr) ->
    case uri_string:dissect_query(QueryStr) of
        Pairs when is_list(Pairs) ->
            lists:foldl(
                fun
                    ({K, true}, Acc) -> Acc#{workerd_rpc_config:to_binary(K) => <<"true">>};
                    ({K, V}, Acc) -> Acc#{workerd_rpc_config:to_binary(K) => workerd_rpc_config:to_binary(V)}
                end,
                #{},
                Pairs
            );
        _ ->
            #{}
    end.

parse_headers([], Acc) ->
    Acc;
parse_headers([<<>> | Rest], Acc) ->
    parse_headers(Rest, Acc);
parse_headers([Line | Rest], Acc) ->
    case binary:split(Line, <<":">>) of
        [Name, Val] ->
            Key = string:lowercase(string:trim(Name)),
            CleanVal = string:trim(Val),
            parse_headers(Rest, Acc#{Key => CleanVal});
        _ ->
            parse_headers(Rest, Acc)
    end.

maybe_send_continue(Sock, Headers) ->
    case string:lowercase(maps:get(<<"expect">>, Headers, <<>>)) of
        <<"100-continue">> ->
            gen_tcp:send(Sock, <<"HTTP/1.1 100 Continue\r\n\r\n">>);
        _ ->
            ok
    end.

read_body(Sock, Buf, Headers) ->
    TransferEnc = string:lowercase(maps:get(<<"transfer-encoding">>, Headers, <<>>)),
    case binary:match(TransferEnc, <<"chunked">>) =/= nomatch of
        true ->
            read_chunked_body(Sock, Buf, <<>>, 0);
        false ->
            Len = workerd_rpc_config:to_integer(maps:get(<<"content-length">>, Headers, 0), 0),
            if
                Len < 0 -> {error, bad_request};
                Len > ?MAX_BODY_BYTES -> {error, payload_too_large};
                Len =:= 0 -> {ok, <<>>, Buf};
                true -> read_exact_body(Sock, Buf, Len)
            end
    end.

read_exact_body(_Sock, Buf, Len) when byte_size(Buf) >= Len ->
    <<Body:Len/binary, Rest/binary>> = Buf,
    {ok, Body, Rest};
read_exact_body(Sock, Buf, Len) ->
    case gen_tcp:recv(Sock, 0, ?REQ_TIMEOUT_MS) of
        {ok, Chunk} ->
            read_exact_body(Sock, <<Buf/binary, Chunk/binary>>, Len);
        {error, Reason} ->
            {error, Reason}
    end.

read_chunked_body(Sock, Buf, Acc, Total) ->
    case read_until(Sock, Buf, <<"\r\n">>, 4096) of
        {ok, SizeLine, Rest} ->
            SizeHex = hd(binary:split(string:trim(SizeLine), <<";">>)),
            case parse_hex(SizeHex) of
                {ok, 0} ->
                    consume_chunk_trailers(Sock, Rest, Acc);
                {ok, ChunkSize} when Total + ChunkSize > ?MAX_BODY_BYTES ->
                    {error, payload_too_large};
                {ok, ChunkSize} ->
                    case read_exact_body(Sock, Rest, ChunkSize + 2) of
                        {ok, <<Chunk:ChunkSize/binary, "\r\n">>, AfterChunk} ->
                            read_chunked_body(Sock, AfterChunk, <<Acc/binary, Chunk/binary>>, Total + ChunkSize);
                        {ok, _, _} ->
                            {error, bad_request};
                        Err ->
                            Err
                    end;
                error ->
                    {error, bad_request}
            end;
        Err ->
            Err
    end.

consume_chunk_trailers(Sock, Buf, Acc) ->
    case Buf of
        <<"\r\n", Rest/binary>> ->
            {ok, Acc, Rest};
        _ ->
            case read_until(Sock, Buf, <<"\r\n">>, 4096) of
                {ok, <<>>, Rest} -> {ok, Acc, Rest};
                {ok, _Trailer, Rest} -> consume_chunk_trailers(Sock, Rest, Acc);
                Err -> Err
            end
    end.

parse_hex(Bin) ->
    try {ok, binary_to_integer(string:trim(Bin), 16)}
    catch _:_ -> error
    end.

should_keep_alive(#{version := Version, headers := Headers}) ->
    Conn = string:lowercase(maps:get(<<"connection">>, Headers, <<>>)),
    case Version of
        <<"HTTP/1.1">> -> Conn =/= <<"close">>;
        _ -> Conn =:= <<"keep-alive">>
    end.

json_reply(Status, Term) ->
    {reply, Status, [{<<"Content-Type">>, <<"application/json">>}], workerd_rpc_config:json_encode(Term)}.

send_json_response(Sock, Status, Term, KeepAlive) ->
    send_http_response(
        Sock,
        <<"GET">>,
        Status,
        [{<<"Content-Type">>, <<"application/json">>}],
        workerd_rpc_config:json_encode(Term),
        KeepAlive
    ).

send_http_response(Sock, Method, Status, ExtraHeaders, Body, KeepAlive) ->
    ConnVal = case KeepAlive of
        true -> <<"keep-alive">>;
        false -> <<"close">>
    end,
    HeadersIolist = [
        [K, <<": ">>, V, <<"\r\n">>] || {K, V} <- ExtraHeaders
    ],
    WireBody = case Method of
        <<"HEAD">> -> <<>>;
        _ -> Body
    end,
    ContentLen = case Method of
        <<"HEAD">> ->
            case lists:keyfind(<<"X-R2-Size">>, 1, ExtraHeaders) of
                {_, SzBin} -> SzBin;
                false -> integer_to_binary(byte_size(Body))
            end;
        _ ->
            integer_to_binary(byte_size(Body))
    end,
    Resp = [
        <<"HTTP/1.1 ">>, integer_to_binary(Status), <<" ">>, reason_phrase(Status), <<"\r\n">>,
        HeadersIolist,
        <<"Content-Length: ">>, ContentLen, <<"\r\n">>,
        <<"Connection: ">>, ConnVal, <<"\r\n">>,
        <<"\r\n">>,
        WireBody
    ],
    gen_tcp:send(Sock, Resp).

reason_phrase(200) -> <<"OK">>;
reason_phrase(201) -> <<"Created">>;
reason_phrase(204) -> <<"No Content">>;
reason_phrase(400) -> <<"Bad Request">>;
reason_phrase(401) -> <<"Unauthorized">>;
reason_phrase(403) -> <<"Forbidden">>;
reason_phrase(404) -> <<"Not Found">>;
reason_phrase(405) -> <<"Method Not Allowed">>;
reason_phrase(409) -> <<"Conflict">>;
reason_phrase(412) -> <<"Precondition Failed">>;
reason_phrase(413) -> <<"Payload Too Large">>;
reason_phrase(500) -> <<"Internal Server Error">>;
reason_phrase(501) -> <<"Not Implemented">>;
reason_phrase(502) -> <<"Bad Gateway">>;
reason_phrase(504) -> <<"Gateway Timeout">>;
reason_phrase(_) -> <<"OK">>.

%%%===================================================================
%%% Miscellaneous Helpers
%%%===================================================================

with_json_object(Body, Fun) ->
    case workerd_rpc_config:json_decode(Body) of
        {ok, Map} when is_map(Map) ->
            Fun(Map);
        _ ->
            json_reply(400, #{
                <<"ok">> => false,
                <<"error">> => #{<<"code">> => <<"invalid_json">>, <<"message">> => <<"Expected JSON object">>}
            })
    end.

check_federation_request_auth(Headers) ->
    Expected = maps:get(<<"federation_token">>, workerd_rpc_federation:pop_info(), workerd_rpc_config:federation_token()),
    case Expected of
        <<>> ->
            ok;
        _ ->
            Provided = maps:get(<<"x-workerd-federation-token">>, Headers,
                        maps:get(<<"x-workerd-operator-token">>, Headers, undefined)),
            case Provided =:= Expected of
                true -> ok;
                false -> {error, unauthorized}
            end
    end.

split_path(Path) ->
    Parts = binary:split(Path, <<"/">>, [global]),
    [percent_decode(P) || P <- Parts, P =/= <<>>].

percent_decode(Bin) ->
    case uri_string:percent_decode(Bin) of
        Decoded when is_binary(Decoded) -> Decoded;
        _ -> Bin
    end.

join_segments(Parts) ->
    iolist_to_binary(lists:join(<<"/">>, Parts)).

extract_auth_token(Headers, Query) ->
    case maps:get(<<"x-workerd-operator-token">>, Headers, undefined) of
        undefined ->
            case maps:get(<<"authorization">>, Headers, undefined) of
                <<"Bearer ", Token/binary>> -> string:trim(Token);
                <<"bearer ", Token/binary>> -> string:trim(Token);
                _ -> maps:get(<<"token">>, Query, undefined)
            end;
        Token ->
            Token
    end.

kv_namespace_from_headers(Headers) ->
    case maps:get(<<"x-kv-namespace">>, Headers, undefined) of
        undefined ->
            maps:get(<<"x-workerd-binding-namespace">>, Headers, <<"default">>);
        Ns ->
            Ns
    end.

enrich_binding_params(Map0, Headers) ->
    Map1 = maybe_put_default(<<"worker">>, maps:get(<<"x-worker-name">>, Headers, undefined), Map0),
    Map2 = maybe_put_default(<<"binding_type">>, maps:get(<<"x-binding-type">>, Headers, undefined), Map1),
    maybe_put_default(<<"binding_name">>, maps:get(<<"x-binding-name">>, Headers, undefined), Map2).

maybe_put_default(_Key, undefined, Map) ->
    Map;
maybe_put_default(Key, Val, Map) ->
    case maps:get(Key, Map, <<>>) of
        <<>> -> Map#{Key => Val};
        undefined -> Map#{Key => Val};
        _ -> Map
    end.

normalize_events_list(Events) when is_list(Events) -> Events;
normalize_events_list(Single) -> [Single].

maybe_decode_json_or_raw(<<>>) ->
    <<>>;
maybe_decode_json_or_raw(Body) ->
    case workerd_rpc_config:json_decode(Body) of
        {ok, Decoded} -> Decoded;
        {error, _} -> Body
    end.

safe_close(Sock) ->
    try gen_tcp:close(Sock) catch _:_ -> ok end.
