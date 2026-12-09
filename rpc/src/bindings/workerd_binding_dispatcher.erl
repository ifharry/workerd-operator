-module(workerd_binding_dispatcher).
-behaviour(workerd_native_binding).

%% Cloudflare Workers for Platforms Dispatcher ([[dispatch_namespaces]],
%% Wrangler type: dispatch_namespace).
%%
%% Native operator-runtime binding (requires_downstream = false):
%%   - Maintains a dispatch namespace -> script routing table in public ETS.
%%   - Falls back to resolving deployed Workers in workerd_rpc_registry
%%     (matching <dispatch_ns>--<script>, {dispatch_ns, script}, {caller_ns, script},
%%      or {default/any, script}).
%%   - Proxies HTTP requests to the target Worker's workerd Service via Erlang
%%     httpc, injecting Cloudflare Workers for Platforms dispatch context headers
%%     (X-Workerd-Dispatch-Namespace, X-Workerd-Dispatch-Script, X-Workerd-Props,
%%      X-Workerd-Dispatch-Args, X-Workerd-Dispatch-Limits, X-Workerd-Limit-*).

-export([
    info/0,
    init/1,
    handle_rpc/3,
    handle_http/5,
    stats/0
]).

-define(DISPATCH_TAB, workerd_dispatcher_scripts).
-define(DEFAULT_TIMEOUT_MS, 15000).
-define(DEFAULT_CONNECT_TIMEOUT_MS, 5000).

%%%===================================================================
%%% workerd_native_binding callbacks
%%%===================================================================

info() ->
    #{
        key => <<"dispatcher">>,
        name => <<"Dispatcher (Workers for Platforms)">>,
        wrangler_types => [<<"dispatch_namespace">>],
        category => <<"Compute & Routing">>,
        description => <<"Dynamic dispatch namespace routing to multi-tenant user Workers">>,
        toml_block => <<"[[dispatch_namespaces]]">>,
        docs_url => <<"https://developers.cloudflare.com/cloudflare-for-platforms/workers-for-platforms/configuration/dynamic-dispatch/">>,
        default_enabled => true,
        backend => <<"native_runtime">>,
        requires_downstream => false,
        downstream_configured => true,
        downstream_provider => <<"workerd_rpc_registry">>,
        downstream_hint => <<"Native operator-runtime Worker registry and HTTP proxy; no external downstream required">>,
        methods => [
            <<"dispatch">>,
            <<"register_script">>,
            <<"unregister_script">>,
            <<"list_scripts">>,
            <<"list_namespaces">>
        ]
    }.

init(Config) ->
    ensure_tables(),
    seed_static_config(workerd_rpc_config:ensure_map(Config)),
    ok.

stats() ->
    {NsCount, ScriptCount} = table_counts(),
    #{
        <<"resource_count">> => ScriptCount,
        <<"namespace_count">> => NsCount,
        <<"script_count">> => ScriptCount,
        <<"requires_downstream">> => false,
        <<"downstream_configured">> => true
    }.

%%%===================================================================
%%% RPC Operations (POST /rpc/v1/native/dispatcher/:op & TCP RPC)
%%%===================================================================

handle_rpc(<<"register_script">>, Payload, _Meta) ->
    ensure_tables(),
    Ns = pick_namespace(Payload, #{}),
    Script = trim_bin(pick_bin(Payload, [<<"script">>, <<"script_name">>, <<"name">>], <<>>)),
    ServiceUrl = trim_bin(pick_bin(Payload, [<<"service_url">>, <<"url">>, <<"upstream_url">>], <<>>)),
    Worker = trim_bin(pick_bin(Payload, [<<"worker">>, <<"target_worker">>], <<>>)),
    WorkerNs = norm_non_empty(
        trim_bin(pick_bin(Payload, [<<"worker_namespace">>, <<"k8s_namespace">>], <<"default">>)),
        <<"default">>
    ),
    case Script of
        <<>> ->
            {error, <<"invalid_params">>, <<"script (or script_name) is required">>};
        _ ->
            case validate_target_spec(ServiceUrl, Worker) of
                ok ->
                    Now = workerd_rpc_config:iso8601_now(),
                    ExistingCreatedAt = case ets:lookup(?DISPATCH_TAB, {Ns, Script}) of
                        [{_, #{<<"created_at">> := CA}}] when is_binary(CA), CA =/= <<>> -> CA;
                        _ -> Now
                    end,
                    Tags = normalize_tags(maps:get(<<"tags">>, Payload, [])),
                    Outbound = normalize_optional_map(maps:get(<<"outbound">>, Payload, undefined)),
                    Metadata = workerd_rpc_config:ensure_map(maps:get(<<"metadata">>, Payload, #{})),
                    Record = #{
                        <<"namespace">> => Ns,
                        <<"script">> => Script,
                        <<"service_url">> => ServiceUrl,
                        <<"worker">> => Worker,
                        <<"worker_namespace">> => WorkerNs,
                        <<"tags">> => Tags,
                        <<"outbound">> => Outbound,
                        <<"metadata">> => Metadata,
                        <<"created_at">> => ExistingCreatedAt,
                        <<"updated_at">> => Now
                    },
                    ets:insert(?DISPATCH_TAB, {{Ns, Script}, Record}),
                    {ok, #{
                        <<"registered">> => true,
                        <<"namespace">> => Ns,
                        <<"script">> => Record
                    }};
                {error, Code, Msg} ->
                    {error, Code, Msg}
            end
    end;

handle_rpc(<<"unregister_script">>, Payload, _Meta) ->
    ensure_tables(),
    Ns = pick_namespace(Payload, #{}),
    Script = trim_bin(pick_bin(Payload, [<<"script">>, <<"script_name">>, <<"name">>], <<>>)),
    case Script of
        <<>> ->
            {error, <<"invalid_params">>, <<"script (or script_name) is required">>};
        _ ->
            Existed = ets:member(?DISPATCH_TAB, {Ns, Script}),
            ets:delete(?DISPATCH_TAB, {Ns, Script}),
            {ok, #{
                <<"unregistered">> => Existed,
                <<"namespace">> => Ns,
                <<"script">> => Script
            }}
    end;

handle_rpc(<<"list_scripts">>, Payload, _Meta) ->
    ensure_tables(),
    NsFilter = trim_bin(pick_bin(Payload, [<<"namespace">>, <<"dispatch_namespace">>], <<>>)),
    TagFilter = trim_bin(pick_bin(Payload, [<<"tag">>], <<>>)),
    All = [Rec || {_K, Rec} <- ets:tab2list(?DISPATCH_TAB)],
    Filtered1 = case NsFilter of
        <<>> -> All;
        Ns -> [R || R <- All, maps:get(<<"namespace">>, R, <<>>) =:= Ns]
    end,
    Filtered2 = case TagFilter of
        <<>> -> Filtered1;
        Tag -> [R || R <- Filtered1, lists:member(Tag, maps:get(<<"tags">>, R, []))]
    end,
    Sorted = lists:sort(
        fun(A, B) ->
            {maps:get(<<"namespace">>, A, <<>>), maps:get(<<"script">>, A, <<>>)} =<
                {maps:get(<<"namespace">>, B, <<>>), maps:get(<<"script">>, B, <<>>)}
        end,
        Filtered2
    ),
    {ok, #{
        <<"namespace">> => NsFilter,
        <<"scripts">> => Sorted,
        <<"count">> => length(Sorted)
    }};

handle_rpc(<<"list_namespaces">>, _Payload, _Meta) ->
    ensure_tables(),
    Counts = ets:foldl(
        fun({{Ns, _Script}, _Rec}, Acc) ->
            maps:update_with(Ns, fun(C) -> C + 1 end, 1, Acc)
        end,
        #{},
        ?DISPATCH_TAB
    ),
    Items = lists:sort(
        fun(A, B) -> maps:get(<<"namespace">>, A) =< maps:get(<<"namespace">>, B) end,
        [#{<<"namespace">> => Ns, <<"script_count">> => Cnt} || {Ns, Cnt} <- maps:to_list(Counts)]
    ),
    {ok, #{
        <<"namespaces">> => Items,
        <<"count">> => length(Items)
    }};

handle_rpc(<<"dispatch">>, Payload, Meta) ->
    ensure_tables(),
    Ns = pick_namespace(Payload, Meta),
    Script = trim_bin(pick_bin(Payload, [<<"script">>, <<"script_name">>, <<"name">>], <<>>)),
    case Script of
        <<>> ->
            {error, <<"invalid_params">>, <<"script (or script_name) is required">>};
        _ ->
            case resolve_target(Ns, Script, Meta) of
                {error, Code, Msg} ->
                    {error, Code, Msg};
                {ok, TargetInfo} ->
                    Method = string:uppercase(trim_bin(pick_bin(Payload, [<<"method">>], <<"GET">>))),
                    BaseServiceUrl = maps:get(<<"service_url">>, TargetInfo),
                    {PathAndQuery, FwdHost, FwdProto} = extract_rpc_path_and_query(Payload),
                    TargetUrl = build_target_url(BaseServiceUrl, PathAndQuery),
                    ReqHeaders0 = normalize_headers_map(maps:get(<<"headers">>, Payload, #{})),
                    ReqHeaders1 = maybe_add_forwarded_headers(ReqHeaders0, FwdHost, FwdProto),
                    ReqHeaders2 = inject_dispatch_context_headers(ReqHeaders1, Ns, Script, Payload, TargetInfo),
                    BodyBin = extract_rpc_body(Payload),
                    TimeoutMs = timeout_from_payload(Payload, Meta),
                    case execute_proxy_request(Method, TargetUrl, ReqHeaders2, BodyBin, TimeoutMs) of
                        {ok, Status, RespHeaders, RespBody} ->
                            RespHeadersMap = headers_list_to_map(RespHeaders),
                            {BodyField, BodyEncoding} = safe_json_body(RespBody),
                            {ok, #{
                                <<"status">> => Status,
                                <<"headers">> => RespHeadersMap,
                                <<"body">> => BodyField,
                                <<"body_base64">> => base64:encode(RespBody),
                                <<"body_encoding">> => BodyEncoding,
                                <<"namespace">> => Ns,
                                <<"script">> => Script,
                                <<"target_url">> => TargetUrl,
                                <<"resolved_via">> => maps:get(<<"resolved_via">>, TargetInfo, <<"dispatch_table">>)
                            }};
                        {error, Code, Msg} ->
                            {error, Code, Msg}
                    end
            end
    end;

handle_rpc(Op, _Payload, _Meta) ->
    {error, <<"unsupported_op">>, <<"Unsupported dispatcher op: ", Op/binary>>}.

%%%===================================================================
%%% Raw HTTP Proxy (GET/POST/PUT/PATCH/DELETE/HEAD /rpc/v1/native/dispatcher/...)
%%%===================================================================

handle_http(<<"GET">>, [<<"namespaces">>], _Headers, _Body, Meta) ->
    case handle_rpc(<<"list_namespaces">>, #{}, Meta) of
        {ok, Res} ->
            json_reply(200, Res#{<<"ok">> => true});
        {error, Code, Msg} ->
            json_error(400, Code, Msg)
    end;

handle_http(<<"GET">>, [<<"namespaces">>, Ns, <<"scripts">>], _Headers, _Body, Meta) ->
    case handle_rpc(<<"list_scripts">>, #{<<"namespace">> => Ns}, Meta) of
        {ok, Res} ->
            json_reply(200, Res#{<<"ok">> => true});
        {error, Code, Msg} ->
            json_error(400, Code, Msg)
    end;

handle_http(Method, [<<"proxy">>, Ns, Script | RestPath], Headers, Body, Meta) ->
    ensure_tables(),
    NormNs = norm_non_empty(trim_bin(Ns), <<"default">>),
    NormScript = trim_bin(Script),
    case NormScript of
        <<>> ->
            dispatch_http_error(400, <<"invalid_params">>, <<"script name is required">>);
        _ ->
            case resolve_target(NormNs, NormScript, Meta) of
                {error, <<"script_not_found">> = Code, Msg} ->
                    dispatch_http_error(404, Code, Msg);
                {error, Code, Msg} ->
                    dispatch_http_error(400, Code, Msg);
                {ok, TargetInfo} ->
                    BaseServiceUrl = maps:get(<<"service_url">>, TargetInfo),
                    Query = workerd_rpc_config:ensure_map(maps:get(<<"query">>, Meta, #{})),
                    {PathAndQuery, FwdHost, FwdProto} = extract_http_path_and_query(RestPath, Query, Headers),
                    TargetUrl = build_target_url(BaseServiceUrl, PathAndQuery),
                    CleanHeaders0 = strip_internal_request_headers(Headers),
                    CleanHeaders1 = maybe_add_forwarded_headers(CleanHeaders0, FwdHost, FwdProto),
                    CleanHeaders2 = ensure_http_dispatch_headers(CleanHeaders1, NormNs, NormScript, TargetInfo),
                    TimeoutMs = timeout_from_meta(Meta),
                    case execute_proxy_request(string:uppercase(Method), TargetUrl, CleanHeaders2, Body, TimeoutMs) of
                        {ok, Status, RespHeaders, RespBody} ->
                            FilteredRespHeaders = filter_hop_by_hop_response_headers(RespHeaders),
                            {reply, Status, FilteredRespHeaders, RespBody};
                        {error, Code, Msg} ->
                            dispatch_http_error(502, Code, Msg)
                    end
            end
    end;

handle_http(_Method, _SubPath, _Headers, _Body, _Meta) ->
    json_error(404, <<"not_found">>,
        <<"Unknown dispatcher route; use POST /rpc/v1/native/dispatcher/:op or /rpc/v1/native/dispatcher/proxy/:namespace/:script/*">>).

%%%===================================================================
%%% Target Worker Resolution (ETS Dispatch Table + workerd_rpc_registry)
%%%===================================================================

resolve_target(Ns, Script, Meta) ->
    CallerK8sNs = norm_non_empty(
        trim_bin(pick_bin(Meta, [<<"namespace">>], <<"default">>)),
        <<"default">>
    ),
    case ets:lookup(?DISPATCH_TAB, {Ns, Script}) of
        [{_, Rec}] ->
            case trim_bin(maps:get(<<"service_url">>, Rec, <<>>)) of
                <<>> ->
                    TargetWorker = norm_non_empty(trim_bin(maps:get(<<"worker">>, Rec, <<>>)), Script),
                    TargetK8sNs = norm_non_empty(trim_bin(maps:get(<<"worker_namespace">>, Rec, <<>>)), CallerK8sNs),
                    case resolve_from_registry_candidates([{TargetK8sNs, TargetWorker}, {undefined, TargetWorker}]) of
                        {ok, Url, Route} ->
                            {ok, #{
                                <<"service_url">> => Url,
                                <<"record">> => Rec,
                                <<"route">> => Route,
                                <<"resolved_via">> => <<"dispatch_table+registry">>
                            }};
                        not_found ->
                            {error, <<"script_not_found">>,
                             <<"Dispatch script '", Script/binary, "' in namespace '", Ns/binary,
                               "' references worker '", TargetWorker/binary, "' which has no active route">>}
                    end;
                Url ->
                    {ok, #{
                        <<"service_url">> => Url,
                        <<"record">> => Rec,
                        <<"resolved_via">> => <<"dispatch_table">>
                    }}
            end;
        [] ->
            Prefixed = <<Ns/binary, "--", Script/binary>>,
            Candidates = [
                {CallerK8sNs, Prefixed},
                {undefined, Prefixed},
                {Ns, Script},
                {CallerK8sNs, Script},
                {undefined, Script}
            ],
            case resolve_from_registry_candidates(Candidates) of
                {ok, Url, Route} ->
                    {ok, #{
                        <<"service_url">> => Url,
                        <<"route">> => Route,
                        <<"resolved_via">> => <<"workerd_rpc_registry">>
                    }};
                not_found ->
                    {error, <<"script_not_found">>,
                     <<"Script '", Script/binary, "' not found in dispatch namespace '", Ns/binary, "'">>}
            end
    end.

resolve_from_registry_candidates([]) ->
    not_found;
resolve_from_registry_candidates([{Ns, Worker} | Rest]) ->
    case safe_registry_resolve(Ns, Worker) of
        {ok, Route} when is_map(Route) ->
            case trim_bin(maps:get(<<"service_url">>, Route, <<>>)) of
                <<>> ->
                    resolve_from_registry_candidates(Rest);
                Url ->
                    {ok, Url, Route}
            end;
        _ ->
            resolve_from_registry_candidates(Rest)
    end.

safe_registry_resolve(Ns, Worker) ->
    try
        case Ns of
            undefined -> workerd_rpc_registry:route_resolve(Worker);
            _ -> workerd_rpc_registry:route_resolve(Ns, Worker)
        end
    catch
        _:_ ->
            {error, not_found}
    end.

%%%===================================================================
%%% Outbound HTTP Proxy via Erlang httpc
%%%===================================================================

execute_proxy_request(MethodBin, TargetUrl, HeadersMap, BodyBin, TimeoutMs) ->
    ensure_httpc(),
    HttpMethod = to_httpc_method(MethodBin),
    HeaderList = [
        {binary_to_list(K), binary_to_list(V)}
        || {K, V} <- maps:to_list(HeadersMap)
    ],
    UrlStr = binary_to_list(TargetUrl),
    Body = case BodyBin of
        B when is_binary(B) -> B;
        _ -> <<>>
    end,
    Req = case HttpMethod of
        M when M =:= get; M =:= head; M =:= options; M =:= trace ->
            {UrlStr, HeaderList};
        delete when Body =:= <<>> ->
            {UrlStr, HeaderList};
        _ ->
            ContentType = find_content_type(HeadersMap),
            CleanedHdrs = [
                {K, V} || {K, V} <- HeaderList, string:lowercase(K) =/= "content-type"
            ],
            {UrlStr, CleanedHdrs, ContentType, Body}
    end,
    HttpOpts = [
        {timeout, TimeoutMs},
        {connect_timeout, min(TimeoutMs, ?DEFAULT_CONNECT_TIMEOUT_MS)},
        {autoredirect, false}
    ],
    case httpc:request(HttpMethod, Req, HttpOpts, [{body_format, binary}]) of
        {ok, {{_Vsn, Status, _Reason}, RespHeaders, RespBody}} ->
            NormHeaders = [
                {workerd_rpc_config:to_binary(K), workerd_rpc_config:to_binary(V)}
                || {K, V} <- RespHeaders
            ],
            {ok, Status, NormHeaders, ensure_binary(RespBody)};
        {error, Reason} ->
            Msg = iolist_to_binary(io_lib:format(
                "Dispatch proxy request to ~s failed: ~p",
                [TargetUrl, Reason]
            )),
            {error, <<"upstream_error">>, Msg}
    end.

ensure_httpc() ->
    case whereis(httpc_manager) of
        undefined ->
            _ = application:ensure_all_started(inets),
            ok;
        _ ->
            ok
    end.

to_httpc_method(<<"GET">>) -> get;
to_httpc_method(<<"POST">>) -> post;
to_httpc_method(<<"PUT">>) -> put;
to_httpc_method(<<"PATCH">>) -> patch;
to_httpc_method(<<"DELETE">>) -> delete;
to_httpc_method(<<"HEAD">>) -> head;
to_httpc_method(<<"OPTIONS">>) -> options;
to_httpc_method(<<"TRACE">>) -> trace;
to_httpc_method(_) -> get.

find_content_type(HeadersMap) ->
    case maps:get(<<"content-type">>, HeadersMap, undefined) of
        undefined -> "application/octet-stream";
        <<>> -> "application/octet-stream";
        CT -> binary_to_list(CT)
    end.

%%%===================================================================
%%% Dispatch Context Headers & URL Handling
%%%===================================================================

inject_dispatch_context_headers(Headers0, Ns, Script, Payload, TargetInfo) ->
    H1 = Headers0#{
        <<"x-workerd-dispatch-namespace">> => Ns,
        <<"x-workerd-dispatch-script">> => Script
    },
    Opts = workerd_rpc_config:ensure_map(maps:get(<<"options">>, Payload, #{})),
    Args = maps:get(<<"args">>, Payload, undefined),
    Props = pick_props(Payload, Args, Opts),
    H2 = case Props of
        undefined -> H1;
        _ -> H1#{<<"x-workerd-props">> => encode_base64_json(Props)}
    end,
    H3 = case Args of
        undefined -> H2;
        null -> H2;
        _ -> H2#{<<"x-workerd-dispatch-args">> => encode_base64_json(Args)}
    end,
    Limits = pick_map_val([
        maps:get(<<"limits">>, Opts, undefined),
        maps:get(<<"limits">>, Payload, undefined)
    ]),
    H4 = case Limits of
        undefined ->
            H3;
        LimMap ->
            L1 = H3#{<<"x-workerd-dispatch-limits">> => workerd_rpc_config:json_encode(LimMap)},
            L2 = maybe_put_limit_header(L1, <<"x-workerd-limit-cpu-ms">>,
                [<<"cpuMs">>, <<"cpu_ms">>], LimMap),
            maybe_put_limit_header(L2, <<"x-workerd-limit-subrequests">>,
                [<<"subRequests">>, <<"sub_requests">>], LimMap)
    end,
    RecOutbound = case maps:get(<<"record">>, TargetInfo, undefined) of
        Rec when is_map(Rec) -> maps:get(<<"outbound">>, Rec, undefined);
        _ -> undefined
    end,
    Outbound = pick_map_val([
        maps:get(<<"outbound">>, Opts, undefined),
        maps:get(<<"outbound">>, Payload, undefined),
        RecOutbound
    ]),
    case Outbound of
        undefined -> H4;
        OutMap -> H4#{<<"x-workerd-dispatch-outbound">> => workerd_rpc_config:json_encode(OutMap)}
    end.

ensure_http_dispatch_headers(Headers0, Ns, Script, TargetInfo) ->
    H1 = Headers0#{
        <<"x-workerd-dispatch-namespace">> => Ns,
        <<"x-workerd-dispatch-script">> => Script
    },
    case maps:is_key(<<"x-workerd-dispatch-outbound">>, H1) of
        true ->
            H1;
        false ->
            case maps:get(<<"record">>, TargetInfo, undefined) of
                #{<<"outbound">> := OutMap} when is_map(OutMap) ->
                    H1#{<<"x-workerd-dispatch-outbound">> => workerd_rpc_config:json_encode(OutMap)};
                _ ->
                    H1
            end
    end.

pick_props(Payload, Args, Opts) ->
    case maps:find(<<"props">>, Opts) of
        {ok, V} when V =/= undefined ->
            V;
        _ ->
            case maps:find(<<"props">>, Payload) of
                {ok, V} when V =/= undefined ->
                    V;
                _ ->
                    case Args of
                        M when is_map(M) ->
                            case maps:find(<<"props">>, M) of
                                {ok, V} when V =/= undefined -> V;
                                _ -> undefined
                            end;
                        _ ->
                            undefined
                    end
            end
    end.

pick_map_val([]) ->
    undefined;
pick_map_val([M | _Rest]) when is_map(M), map_size(M) > 0 ->
    M;
pick_map_val([_ | Rest]) ->
    pick_map_val(Rest).

maybe_put_limit_header(Headers, HeaderName, Keys, Map) ->
    case find_first_key(Keys, Map) of
        undefined -> Headers;
        Val -> Headers#{HeaderName => workerd_rpc_config:to_binary(Val)}
    end.

find_first_key([], _Map) ->
    undefined;
find_first_key([K | Rest], Map) ->
    case maps:find(K, Map) of
        {ok, V} when V =/= undefined, V =/= null -> V;
        _ -> find_first_key(Rest, Map)
    end.

encode_base64_json(Val) ->
    base64:encode(workerd_rpc_config:json_encode(Val)).

extract_rpc_path_and_query(Payload) ->
    RawUrl = trim_bin(pick_bin(Payload, [<<"url">>], <<>>)),
    case RawUrl of
        <<>> ->
            Path0 = trim_bin(pick_bin(Payload, [<<"path">>], <<"/">>)),
            Path1 = ensure_leading_slash(Path0),
            QueryStr = encode_query_param(maps:get(<<"query">>, Payload, undefined)),
            {append_query(Path1, QueryStr), <<>>, <<>>};
        _ ->
            parse_target_url_parts(RawUrl)
    end.

extract_http_path_and_query(RestPath, QueryMap, Headers) ->
    case trim_bin(maps:get(<<"x-workerd-dispatch-target-url">>, Headers, <<>>)) of
        <<>> ->
            Path = case RestPath of
                [] -> <<"/">>;
                _ -> <<"/", (iolist_to_binary(lists:join(<<"/">>, [uri_string:quote(Seg) || Seg <- RestPath])))/binary>>
            end,
            QueryStr = encode_query_param(QueryMap),
            {append_query(Path, QueryStr), <<>>, <<>>};
        TargetUrlHdr ->
            parse_target_url_parts(TargetUrlHdr)
    end.

parse_target_url_parts(RawUrl) ->
    case uri_string:parse(RawUrl) of
        Map when is_map(Map) ->
            Path0 = maps:get(path, Map, <<"/">>),
            Path = case Path0 of
                <<>> -> <<"/">>;
                _ -> ensure_leading_slash(Path0)
            end,
            Query = maps:get(query, Map, <<>>),
            Host0 = maps:get(host, Map, <<>>),
            Host = case maps:get(port, Map, undefined) of
                Port when is_integer(Port), Host0 =/= <<>> ->
                    <<Host0/binary, ":", (integer_to_binary(Port))/binary>>;
                _ ->
                    Host0
            end,
            Proto = maps:get(scheme, Map, <<>>),
            {append_query(Path, Query), Host, Proto};
        _ ->
            {ensure_leading_slash(RawUrl), <<>>, <<>>}
    end.

build_target_url(BaseUrl, PathAndQuery) ->
    CleanBase = strip_trailing_slash(BaseUrl),
    CleanPath = ensure_leading_slash(PathAndQuery),
    <<CleanBase/binary, CleanPath/binary>>.

strip_trailing_slash(Bin) ->
    Size = byte_size(Bin),
    case Size > 0 andalso binary:at(Bin, Size - 1) =:= $/ of
        true -> strip_trailing_slash(binary:part(Bin, 0, Size - 1));
        false -> Bin
    end.

ensure_leading_slash(<<>>) -> <<"/">>;
ensure_leading_slash(<<"/", _/binary>> = P) -> P;
ensure_leading_slash(P) -> <<"/", P/binary>>.

append_query(Path, <<>>) -> Path;
append_query(Path, Q) ->
    case binary:match(Path, <<"?">>) of
        nomatch -> <<Path/binary, "?", Q/binary>>;
        _ -> <<Path/binary, "&", Q/binary>>
    end.

encode_query_param(undefined) -> <<>>;
encode_query_param(null) -> <<>>;
encode_query_param(<<>>) -> <<>>;
encode_query_param(Bin) when is_binary(Bin) ->
    case Bin of
        <<"?", Rest/binary>> -> Rest;
        _ -> Bin
    end;
encode_query_param(Map) when is_map(Map), map_size(Map) =:= 0 ->
    <<>>;
encode_query_param(Map) when is_map(Map) ->
    Pairs = lists:sort([
        {workerd_rpc_config:to_binary(K), workerd_rpc_config:to_binary(V)}
        || {K, V} <- maps:to_list(Map)
    ]),
    case uri_string:compose_query(Pairs) of
        Q when is_binary(Q) -> Q;
        Q when is_list(Q) -> list_to_binary(Q);
        _ -> <<>>
    end;
encode_query_param(_) ->
    <<>>.

maybe_add_forwarded_headers(Headers0, FwdHost, FwdProto) ->
    H1 = case FwdHost =/= <<>> andalso FwdHost =/= <<"dispatch.internal">>
              andalso not maps:is_key(<<"x-forwarded-host">>, Headers0) of
        true -> Headers0#{<<"x-forwarded-host">> => FwdHost};
        false -> Headers0
    end,
    case FwdProto =/= <<>> andalso not maps:is_key(<<"x-forwarded-proto">>, H1) of
        true -> H1#{<<"x-forwarded-proto">> => FwdProto};
        false -> H1
    end.

strip_internal_request_headers(Headers) ->
    Drop = [
        <<"host">>,
        <<"content-length">>,
        <<"transfer-encoding">>,
        <<"connection">>,
        <<"keep-alive">>,
        <<"proxy-connection">>,
        <<"te">>,
        <<"trailer">>,
        <<"upgrade">>,
        <<"x-workerd-operator-token">>,
        <<"x-workerd-dispatch-target-url">>
    ],
    maps:fold(
        fun(K, V, Acc) ->
            LK = string:lowercase(workerd_rpc_config:to_binary(K)),
            case lists:member(LK, Drop) of
                true -> Acc;
                false -> Acc#{LK => workerd_rpc_config:to_binary(V)}
            end
        end,
        #{},
        workerd_rpc_config:ensure_map(Headers)
    ).

normalize_headers_map(Headers) ->
    strip_internal_request_headers(Headers).

filter_hop_by_hop_response_headers(Headers) ->
    Drop = [
        <<"content-length">>,
        <<"transfer-encoding">>,
        <<"connection">>,
        <<"keep-alive">>,
        <<"proxy-connection">>,
        <<"te">>,
        <<"trailer">>,
        <<"upgrade">>
    ],
    [
        {K, V}
        || {K, V} <- Headers,
        not lists:member(string:lowercase(K), Drop)
    ].

headers_list_to_map(Headers) ->
    lists:foldl(
        fun({K, V}, Acc) ->
            LK = string:lowercase(K),
            case maps:find(LK, Acc) of
                {ok, Prev} -> Acc#{LK => <<Prev/binary, ", ", V/binary>>};
                error -> Acc#{LK => V}
            end
        end,
        #{},
        Headers
    ).

extract_rpc_body(Payload) ->
    case maps:find(<<"body_base64">>, Payload) of
        {ok, B64} when is_binary(B64), B64 =/= <<>> ->
            try base64:decode(B64) catch _:_ -> <<>> end;
        _ ->
            case maps:get(<<"body">>, Payload, undefined) of
                undefined -> <<>>;
                null -> <<>>;
                Bin when is_binary(Bin) -> Bin;
                Map when is_map(Map) -> workerd_rpc_config:json_encode(Map);
                List when is_list(List) -> workerd_rpc_config:json_encode(List);
                Other -> workerd_rpc_config:to_binary(Other)
            end
    end.

safe_json_body(RespBody) ->
    case unicode:characters_to_binary(RespBody, utf8, utf8) of
        Valid when is_binary(Valid) -> {Valid, <<"utf8">>};
        _ -> {null, <<"base64">>}
    end.

%%%===================================================================
%%% ETS Lifecycle, Static Config Seeding & Helpers
%%%===================================================================

ensure_tables() ->
    case ets:whereis(?DISPATCH_TAB) of
        undefined ->
            try
                ets:new(?DISPATCH_TAB, [named_table, public, set, {read_concurrency, true}])
            catch
                error:badarg -> ok
            end;
        _ ->
            ok
    end,
    ok.

table_counts() ->
    case ets:whereis(?DISPATCH_TAB) of
        undefined ->
            {0, 0};
        _ ->
            Entries = ets:tab2list(?DISPATCH_TAB),
            NsSet = lists:usort([Ns || {{Ns, _Script}, _Rec} <- Entries]),
            {length(NsSet), length(Entries)}
    end.

seed_static_config(Config) ->
    FromCfg = maps:get(<<"namespaces">>, Config, #{}),
    seed_namespaces_map(FromCfg),
    case os:getenv("BINDING_DISPATCHER_NAMESPACES_JSON") of
        false ->
            ok;
        "" ->
            ok;
        Raw ->
            case workerd_rpc_config:json_decode(list_to_binary(Raw)) of
                {ok, Map} when is_map(Map) -> seed_namespaces_map(Map);
                _ -> ok
            end
    end.

seed_namespaces_map(Map) when is_map(Map) ->
    maps:foreach(
        fun(Ns, Scripts) when is_map(Scripts) ->
            NsBin = norm_non_empty(trim_bin(workerd_rpc_config:to_binary(Ns)), <<"default">>),
            maps:foreach(
                fun(ScriptName, Spec) ->
                    ScriptBin = trim_bin(workerd_rpc_config:to_binary(ScriptName)),
                    case {ScriptBin, Spec} of
                        {<<>>, _} ->
                            ok;
                        {_, Url} when is_binary(Url) ->
                            _ = handle_rpc(<<"register_script">>, #{
                                <<"namespace">> => NsBin,
                                <<"script">> => ScriptBin,
                                <<"service_url">> => Url
                            }, #{}),
                            ok;
                        {_, SpecMap} when is_map(SpecMap) ->
                            _ = handle_rpc(<<"register_script">>, SpecMap#{
                                <<"namespace">> => NsBin,
                                <<"script">> => ScriptBin
                            }, #{}),
                            ok;
                        _ ->
                            ok
                    end
                end,
                Scripts
            );
        (_, _) ->
            ok
        end,
        Map
    );
seed_namespaces_map(_) ->
    ok.

validate_target_spec(<<>>, <<>>) ->
    {error, <<"invalid_params">>, <<"Either service_url or worker must be provided">>};
validate_target_spec(<<>>, _Worker) ->
    ok;
validate_target_spec(<<"http://", _/binary>>, _Worker) ->
    ok;
validate_target_spec(<<"https://", _/binary>>, _Worker) ->
    ok;
validate_target_spec(BadUrl, _Worker) ->
    {error, <<"invalid_params">>, <<"service_url must start with http:// or https://, got: ", BadUrl/binary>>}.

normalize_tags(List) when is_list(List) ->
    Trimmed = [trim_bin(workerd_rpc_config:to_binary(Raw)) || Raw <- List],
    lists:usort([T || T <- Trimmed, T =/= <<>>]);
normalize_tags(_) ->
    [].

normalize_optional_map(M) when is_map(M), map_size(M) > 0 -> M;
normalize_optional_map(_) -> null.

pick_namespace(Payload, Meta) ->
    Raw = trim_bin(pick_bin(Payload, [<<"namespace">>, <<"dispatch_namespace">>], <<>>)),
    case Raw of
        <<>> ->
            Hdrs = workerd_rpc_config:ensure_map(maps:get(<<"headers">>, Meta, #{})),
            HdrNs = trim_bin(workerd_rpc_config:to_binary(
                maps:get(<<"x-workerd-dispatch-namespace">>, Hdrs, <<>>)
            )),
            norm_non_empty(HdrNs, <<"default">>);
        Ns ->
            Ns
    end.

timeout_from_payload(Payload, Meta) ->
    Default = timeout_from_meta(Meta),
    max(100, workerd_rpc_config:to_integer(maps:get(<<"timeout_ms">>, Payload, Default), Default)).

timeout_from_meta(Meta) ->
    Cfg = workerd_rpc_config:ensure_map(maps:get(<<"config">>, Meta, #{})),
    max(100, workerd_rpc_config:to_integer(maps:get(<<"timeout_ms">>, Cfg, ?DEFAULT_TIMEOUT_MS), ?DEFAULT_TIMEOUT_MS)).

pick_bin(_Map, [], Default) ->
    Default;
pick_bin(Map, [K | Rest], Default) ->
    case maps:find(K, Map) of
        {ok, V} when V =/= undefined, V =/= null ->
            workerd_rpc_config:to_binary(V);
        _ ->
            pick_bin(Map, Rest, Default)
    end.

trim_bin(Bin) when is_binary(Bin) ->
    string:trim(Bin);
trim_bin(Other) ->
    string:trim(workerd_rpc_config:to_binary(Other)).

norm_non_empty(<<>>, Default) -> Default;
norm_non_empty(Val, _Default) -> Val.

ensure_binary(B) when is_binary(B) -> B;
ensure_binary(L) when is_list(L) -> iolist_to_binary(L);
ensure_binary(_) -> <<>>.

json_reply(Status, Term) ->
    {reply, Status, [{<<"Content-Type">>, <<"application/json">>}], workerd_rpc_config:json_encode(Term)}.

json_error(Status, Code, Msg) ->
    json_reply(Status, #{
        <<"ok">> => false,
        <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}
    }).

dispatch_http_error(Status, Code, Msg) ->
    {reply, Status, [
        {<<"Content-Type">>, <<"application/json">>},
        {<<"X-Workerd-Dispatch-Error">>, Code}
    ], workerd_rpc_config:json_encode(#{
        <<"ok">> => false,
        <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}
    })}.
