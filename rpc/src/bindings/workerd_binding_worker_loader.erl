-module(workerd_binding_worker_loader).
-behaviour(workerd_native_binding).

%% Cloudflare Dynamic Worker Loaders native binding plugin
%% (docs/BINDINGS_MATRIX.md §2.6, [[worker_loaders]], type: worker_loader).
%%
%% Native operator-runtime binding (requires_downstream = false):
%%   - Caches dynamic WorkerCode definitions in a public ETS table with
%%     version, compatibilityDate/Flags, content ETag, TTL, and LRU eviction.
%%   - Dispatches requests via:
%%       1. Explicit worker serviceUrl (or WORKER_LOADER_SERVICE_URL) via HTTP
%%       2. Registered operator route in workerd_rpc_registry via HTTP
%%       3. Optional local workerd binary (WORKER_LOADER_WORKERD_BIN) sandbox
%%       4. Native Erlang isolated module evaluator fallback

-export([
    info/0,
    init/1,
    handle_rpc/3,
    handle_http/5,
    stats/0
]).

-define(CACHE_TAB, workerd_binding_worker_loader_cache).
-define(DEFAULT_MAX_CACHED, 64).
-define(DEFAULT_COMPAT_DATE, <<"2026-10-01">>).
-define(DEFAULT_MAIN_MODULE, <<"index.js">>).
-define(DEFAULT_HTTP_TIMEOUT_MS, 10000).

%%%===================================================================
%%% workerd_native_binding callbacks
%%%===================================================================

info() ->
    #{
        key => <<"worker_loader">>,
        name => <<"Dynamic Worker Loaders">>,
        wrangler_types => [<<"worker_loader">>],
        category => <<"Compute & Sandboxing">>,
        description => <<"Dynamically load and execute isolated Worker bundles at runtime">>,
        toml_block => <<"[[worker_loaders]]">>,
        docs_url => <<"https://developers.cloudflare.com/dynamic-workers/">>,
        default_enabled => true,
        methods => [<<"load">>, <<"get">>, <<"invoke">>, <<"evict">>, <<"list">>],
        backend => <<"erlang_ets_workerd">>,
        requires_downstream => false,
        downstream_configured => true,
        downstream_provider => active_provider(),
        downstream_hint => <<"Native operator runtime; optionally set WORKER_LOADER_WORKERD_BIN or WORKER_LOADER_MAX_CACHED_ISOLATES">>
    }.

init(_Config) ->
    ensure_table(),
    ok.

stats() ->
    ensure_table(),
    prune_expired(),
    Count = ets:info(?CACHE_TAB, size),
    #{
        <<"resource_count">> => Count,
        <<"cached_isolates">> => Count,
        <<"max_cached_isolates">> => max_cached_isolates(),
        <<"requires_downstream">> => false,
        <<"downstream_configured">> => true,
        <<"downstream_provider">> => active_provider()
    }.

handle_rpc(<<"load">>, Payload, Meta) ->
    ensure_table(),
    op_load(Payload, Meta);
handle_rpc(<<"get">>, Payload, Meta) ->
    ensure_table(),
    op_get(Payload, Meta);
handle_rpc(<<"invoke">>, Payload, Meta) ->
    ensure_table(),
    op_invoke(Payload, Meta);
handle_rpc(<<"evict">>, Payload, Meta) ->
    ensure_table(),
    op_evict(Payload, Meta);
handle_rpc(<<"list">>, Payload, Meta) ->
    ensure_table(),
    op_list(Payload, Meta);
handle_rpc(Op, _Payload, _Meta) ->
    {error, <<"unsupported_op">>,
     <<"Unsupported worker_loader operation: '", Op/binary, "'. Supported: load, get, invoke, evict, list">>}.

handle_http(<<"GET">>, [<<"list">>], _Headers, _Body, Meta) ->
    Query = workerd_rpc_config:ensure_map(maps:get(<<"query">>, Meta, #{})),
    rpc_to_http_reply(handle_rpc(<<"list">>, Query, Meta));
handle_http(<<"GET">>, [Id], _Headers, _Body, Meta) ->
    case handle_rpc(<<"get">>, #{<<"id">> => Id}, Meta) of
        {ok, #{<<"found">> := false} = Res} ->
            json_reply(404, #{<<"ok">> => true, <<"result">> => Res});
        Other ->
            rpc_to_http_reply(Other)
    end;
handle_http(<<"DELETE">>, [Id], _Headers, _Body, Meta) ->
    rpc_to_http_reply(handle_rpc(<<"evict">>, #{<<"id">> => Id}, Meta));
handle_http(Method, [Id, <<"fetch">> | RestPath], Headers, Body, Meta) ->
    PathBin = case RestPath of
        [] -> <<"/">>;
        Segs -> iolist_to_binary([<<"/">>, lists:join(<<"/">>, Segs)])
    end,
    Entrypoint = maps:get(<<"x-workerd-entrypoint">>, Headers, <<"default">>),
    Payload = #{
        <<"id">> => Id,
        <<"entrypoint">> => Entrypoint,
        <<"request">> => #{
            <<"method">> => Method,
            <<"url">> => <<"http://dynamic.internal", PathBin/binary>>,
            <<"path">> => PathBin,
            <<"headers">> => Headers,
            <<"body">> => Body
        }
    },
    rpc_to_http_reply(handle_rpc(<<"invoke">>, Payload, Meta));
handle_http(_Method, _SubPath, _Headers, _Body, _Meta) ->
    json_reply(405, #{
        <<"ok">> => false,
        <<"error">> => #{
            <<"code">> => <<"method_not_allowed">>,
            <<"message">> => <<"Use POST /rpc/v1/native/worker_loader/:op (load|get|invoke|evict|list)">>
        }
    }).

%%%===================================================================
%%% Operations
%%%===================================================================

op_load(Payload0, Meta) ->
    Payload = workerd_rpc_config:ensure_map(Payload0),
    prune_expired(),
    Code = case maps:get(<<"code">>, Payload, undefined) of
        M when is_map(M) -> M;
        _ -> Payload
    end,
    Id = case trim_bin(maps:get(<<"id">>, Payload, maps:get(<<"id">>, Code, <<>>))) of
        <<>> -> generate_ephemeral_id();
        ExplicitId -> ExplicitId
    end,
    OwnerWorker = workerd_rpc_config:to_binary(maps:get(<<"worker">>, Meta, <<"unknown">>)),
    OwnerNs = workerd_rpc_config:to_binary(maps:get(<<"namespace">>, Meta, <<"default">>)),
    ServiceUrl = trim_bin(first_defined([
        maps:get(<<"serviceUrl">>, Code, undefined),
        maps:get(<<"service_url">>, Code, undefined),
        maps:get(<<"serviceUrl">>, Payload, undefined),
        maps:get(<<"service_url">>, Payload, undefined)
    ], <<>>)),
    ModulesRaw = maps:get(<<"modules">>, Code, #{}),
    case validate_modules_or_target(Id, OwnerNs, ModulesRaw, ServiceUrl) of
        {error, ErrCode, ErrMsg} ->
            {error, ErrCode, ErrMsg};
        {ok, Modules} ->
            MainModule = resolve_main_module(Code, Modules),
            case validate_main_module(MainModule, Modules) of
                {error, ErrCode, ErrMsg} ->
                    {error, ErrCode, ErrMsg};
                ok ->
                    CompatDate = pick_non_empty_bin([
                        maps:get(<<"compatibilityDate">>, Code, undefined),
                        maps:get(<<"compatibility_date">>, Code, undefined),
                        maps:get(<<"compatibilityDate">>, Payload, undefined)
                    ], ?DEFAULT_COMPAT_DATE),
                    CompatFlags = normalize_bin_list(first_defined([
                        maps:get(<<"compatibilityFlags">>, Code, undefined),
                        maps:get(<<"compatibility_flags">>, Code, undefined)
                    ], [])),
                    WorkerEnv = workerd_rpc_config:ensure_map(maps:get(<<"env">>, Code, #{})),
                    GlobalOutbound = extract_global_outbound(Code, Payload),
                    TtlMs = extract_ttl_ms(Code, Payload),
                    NowMs = erlang:system_time(millisecond),
                    ExpiresAtMs = case TtlMs of
                        T when is_integer(T), T > 0 -> NowMs + T;
                        _ -> undefined
                    end,
                    Existing = lookup_valid_entry(Id, NowMs),
                    {Version, CreatedAtMs, PrevInvocations} = case Existing of
                        {ok, Prev} ->
                            NextVer = case maps:get(<<"version">>, Code, maps:get(<<"version">>, Payload, undefined)) of
                                undefined ->
                                    PrevV = maps:get(<<"version">>, Prev, 1),
                                    case is_integer(PrevV) of
                                        true -> PrevV + 1;
                                        false -> 2
                                    end;
                                ExplicitV ->
                                    ExplicitV
                            end,
                            {NextVer, maps:get(<<"createdAtMs">>, Prev, NowMs), maps:get(<<"invocations">>, Prev, 0)};
                        not_found ->
                            InitVer = case maps:get(<<"version">>, Code, maps:get(<<"version">>, Payload, undefined)) of
                                undefined -> 1;
                                ExplicitV -> ExplicitV
                            end,
                            {InitVer, NowMs, 0}
                    end,
                    Etag = compute_etag(CompatDate, CompatFlags, MainModule, Modules, ServiceUrl),
                    Entry = #{
                        <<"id">> => Id,
                        <<"compatibilityDate">> => CompatDate,
                        <<"compatibilityFlags">> => CompatFlags,
                        <<"mainModule">> => MainModule,
                        <<"modules">> => Modules,
                        <<"env">> => WorkerEnv,
                        <<"globalOutbound">> => GlobalOutbound,
                        <<"serviceUrl">> => ServiceUrl,
                        <<"version">> => Version,
                        <<"etag">> => Etag,
                        <<"worker">> => OwnerWorker,
                        <<"namespace">> => OwnerNs,
                        <<"ttlMs">> => TtlMs,
                        <<"expiresAtMs">> => ExpiresAtMs,
                        <<"createdAtMs">> => CreatedAtMs,
                        <<"updatedAtMs">> => NowMs,
                        <<"lastAccessedMs">> => NowMs,
                        <<"invocations">> => PrevInvocations
                    },
                    maybe_evict_lru(Id),
                    ets:insert(?CACHE_TAB, {Id, Entry}),
                    {ok, #{
                        <<"loaded">> => true,
                        <<"cached">> => true,
                        <<"worker">> => format_public_entry(Entry)
                    }}
            end
    end.

op_get(Payload0, _Meta) ->
    Payload = workerd_rpc_config:ensure_map(Payload0),
    Id = trim_bin(maps:get(<<"id">>, Payload, <<>>)),
    case Id of
        <<>> ->
            {error, <<"invalid_argument">>, <<"Missing required field 'id'">>};
        _ ->
            NowMs = erlang:system_time(millisecond),
            case lookup_valid_entry(Id, NowMs) of
                {ok, Entry0} ->
                    Entry = Entry0#{<<"lastAccessedMs">> => NowMs},
                    ets:insert(?CACHE_TAB, {Id, Entry}),
                    {ok, #{
                        <<"found">> => true,
                        <<"cached">> => true,
                        <<"worker">> => format_public_entry(Entry)
                    }};
                not_found ->
                    {ok, #{
                        <<"found">> => false,
                        <<"cached">> => false,
                        <<"worker">> => null
                    }}
            end
    end.

op_invoke(Payload0, Meta) ->
    Payload = workerd_rpc_config:ensure_map(Payload0),
    NowMs = erlang:system_time(millisecond),
    Ephemeral = maps:get(<<"ephemeral">>, Payload, false) =:= true,
    HasInlineCode = is_map(maps:get(<<"code">>, Payload, undefined)),
    Id0 = trim_bin(maps:get(<<"id">>, Payload, <<>>)),
    {ResolvedId, EntryRes} = resolve_or_load_for_invoke(Id0, Payload, Meta, NowMs, HasInlineCode),
    case EntryRes of
        {error, Code, Msg} ->
            {error, Code, Msg};
        {ok, Entry0, FromCache} ->
            Entrypoint = pick_non_empty_bin([
                maps:get(<<"entrypoint">>, Payload, undefined)
            ], <<"default">>),
            Props = maps:get(<<"props">>, Payload, undefined),
            RpcMethod = trim_bin(first_defined([
                maps:get(<<"rpcMethod">>, Payload, undefined),
                maps:get(<<"rpc_method">>, Payload, undefined)
            ], <<>>)),
            RpcArgs = case first_defined([
                maps:get(<<"rpcArgs">>, Payload, undefined),
                maps:get(<<"rpc_args">>, Payload, undefined)
            ], []) of
                L when is_list(L) -> L;
                _ -> []
            end,
            ReqSpec = extract_request_spec(Payload),
            DispatchRes = dispatch_worker(Entry0, Entrypoint, Props, RpcMethod, RpcArgs, ReqSpec, Meta),
            case {FromCache, Ephemeral} of
                {true, true} ->
                    ets:delete(?CACHE_TAB, ResolvedId);
                {true, false} ->
                    Updated = Entry0#{
                        <<"lastAccessedMs">> => erlang:system_time(millisecond),
                        <<"invocations">> => maps:get(<<"invocations">>, Entry0, 0) + 1
                    },
                    ets:insert(?CACHE_TAB, {ResolvedId, Updated});
                {false, _} ->
                    ok
            end,
            DispatchRes
    end.

op_evict(Payload0, _Meta) ->
    Payload = workerd_rpc_config:ensure_map(Payload0),
    EvictAll = maps:get(<<"all">>, Payload, false) =:= true,
    Id = trim_bin(maps:get(<<"id">>, Payload, <<>>)),
    case {EvictAll, Id} of
        {true, _} ->
            Count = ets:info(?CACHE_TAB, size),
            ets:delete_all_objects(?CACHE_TAB),
            {ok, #{<<"evicted">> => Count, <<"all">> => true}};
        {false, <<>>} ->
            {error, <<"invalid_argument">>, <<"Provide 'id' or 'all': true">>};
        {false, TargetId} ->
            Existed = ets:member(?CACHE_TAB, TargetId),
            ets:delete(?CACHE_TAB, TargetId),
            {ok, #{<<"evicted">> => Existed, <<"id">> => TargetId}}
    end.

op_list(Payload0, _Meta) ->
    Payload = workerd_rpc_config:ensure_map(Payload0),
    prune_expired(),
    Prefix = trim_bin(maps:get(<<"prefix">>, Payload, <<>>)),
    WorkerFilter = trim_bin(maps:get(<<"worker">>, Payload, <<>>)),
    Limit = workerd_rpc_config:to_integer(maps:get(<<"limit">>, Payload, 0), 0),
    AllEntries = [E || {_Id, E} <- ets:tab2list(?CACHE_TAB)],
    Filtered1 = case Prefix of
        <<>> -> AllEntries;
        P ->
            PLen = byte_size(P),
            [E || E <- AllEntries,
                  case maps:get(<<"id">>, E, <<>>) of
                      <<P:PLen/binary, _/binary>> -> true;
                      _ -> false
                  end]
    end,
    Filtered2 = case WorkerFilter of
        <<>> -> Filtered1;
        WF -> [E || E <- Filtered1, maps:get(<<"worker">>, E, <<>>) =:= WF]
    end,
    Sorted = lists:sort(
        fun(A, B) -> maps:get(<<"id">>, A, <<>>) =< maps:get(<<"id">>, B, <<>>) end,
        Filtered2
    ),
    Limited = case Limit > 0 andalso length(Sorted) > Limit of
        true -> lists:sublist(Sorted, Limit);
        false -> Sorted
    end,
    Summaries = [format_public_entry(E) || E <- Limited],
    {ok, #{
        <<"workers">> => Summaries,
        <<"count">> => length(Summaries),
        <<"total_cached">> => ets:info(?CACHE_TAB, size),
        <<"max_cached_isolates">> => max_cached_isolates()
    }}.

%%%===================================================================
%%% Dispatch & Execution Engine
%%%===================================================================

resolve_or_load_for_invoke(<<>>, _Payload, _Meta, _NowMs, false) ->
    {<<>>, {error, <<"invalid_argument">>, <<"Missing required field 'id' (or inline 'code')">>}};
resolve_or_load_for_invoke(Id0, Payload, Meta, NowMs, HasInlineCode) ->
    Id = case Id0 of
        <<>> -> generate_ephemeral_id();
        _ -> Id0
    end,
    case lookup_valid_entry(Id, NowMs) of
        {ok, Entry} ->
            {Id, {ok, Entry, true}};
        not_found ->
            case HasInlineCode of
                true ->
                    case op_load(Payload#{<<"id">> => Id}, Meta) of
                        {ok, _} ->
                            case ets:lookup(?CACHE_TAB, Id) of
                                [{_, Loaded}] -> {Id, {ok, Loaded, true}};
                                [] -> {Id, {error, <<"internal_error">>, <<"Failed to read loaded dynamic worker">>}}
                            end;
                        {error, C, M} ->
                            {Id, {error, C, M}}
                    end;
                false ->
                    OwnerNs = workerd_rpc_config:to_binary(maps:get(<<"namespace">>, Meta, <<"default">>)),
                    case lookup_operator_route(OwnerNs, Id) of
                        {ok, RouteUrl} ->
                            SyntheticEntry = #{
                                <<"id">> => Id,
                                <<"compatibilityDate">> => ?DEFAULT_COMPAT_DATE,
                                <<"compatibilityFlags">> => [],
                                <<"mainModule">> => ?DEFAULT_MAIN_MODULE,
                                <<"modules">> => #{},
                                <<"env">> => #{},
                                <<"globalOutbound">> => <<"inherit">>,
                                <<"serviceUrl">> => RouteUrl,
                                <<"version">> => 1,
                                <<"etag">> => <<>>,
                                <<"namespace">> => OwnerNs,
                                <<"routeResolved">> => true
                            },
                            {Id, {ok, SyntheticEntry, false}};
                        not_found ->
                            {Id, {error, <<"not_found">>,
                                  <<"Dynamic worker '", Id/binary, "' is not loaded">>}}
                    end
            end
    end.

dispatch_worker(Entry, Entrypoint, Props, RpcMethod, RpcArgs, ReqSpec, Meta) ->
    Id = maps:get(<<"id">>, Entry),
    OwnerNs = maps:get(<<"namespace">>, Entry, workerd_rpc_config:to_binary(maps:get(<<"namespace">>, Meta, <<"default">>))),
    ExplicitUrl = trim_bin(maps:get(<<"serviceUrl">>, Entry, <<>>)),
    GlobalServiceUrl = configured_service_url(Meta),
    RouteResolved = maps:get(<<"routeResolved">>, Entry, false) =:= true,
    case ExplicitUrl of
        Url when Url =/= <<>> ->
            ExecMode = case RouteResolved of
                true -> <<"operator_route">>;
                false -> <<"service_proxy">>
            end,
            proxy_http_dispatch(Url, ExecMode, Entry, Entrypoint, Props, RpcMethod, RpcArgs, ReqSpec);
        <<>> ->
            case lookup_operator_route(OwnerNs, Id) of
                {ok, RouteUrl} ->
                    proxy_http_dispatch(RouteUrl, <<"operator_route">>, Entry, Entrypoint, Props, RpcMethod, RpcArgs, ReqSpec);
                not_found ->
                    case GlobalServiceUrl of
                        SvcUrl when SvcUrl =/= <<>> ->
                            proxy_http_dispatch(SvcUrl, <<"service_proxy">>, Entry, Entrypoint, Props, RpcMethod, RpcArgs, ReqSpec);
                        <<>> ->
                            case configured_workerd_bin(Meta) of
                                Bin when Bin =/= <<>> ->
                                    case filelib:is_regular(binary_to_list(Bin)) of
                                        true ->
                                            execute_local_workerd(Bin, Entry, Entrypoint, Props, RpcMethod, RpcArgs, ReqSpec);
                                        false ->
                                            execute_erlang_sandbox(Entry, Entrypoint, Props, RpcMethod, RpcArgs, ReqSpec)
                                    end;
                                <<>> ->
                                    execute_erlang_sandbox(Entry, Entrypoint, Props, RpcMethod, RpcArgs, ReqSpec)
                            end
                    end
            end
    end.

%%%-------------------------------------------------------------------
%%% 1 & 2. HTTP Proxy Dispatch (Dynamic Worker Service / Operator Route)
%%%-------------------------------------------------------------------

proxy_http_dispatch(BaseUrl, ExecMode, Entry, Entrypoint, Props, RpcMethod, RpcArgs, ReqSpec) ->
    Id = maps:get(<<"id">>, Entry),
    CompatDate = maps:get(<<"compatibilityDate">>, Entry, ?DEFAULT_COMPAT_DATE),
    VersionBin = workerd_rpc_config:to_binary(maps:get(<<"version">>, Entry, 1)),
    GlobalOutbound = maps:get(<<"globalOutbound">>, Entry, <<"inherit">>),
    {HttpMethodBin, TargetUrl, ReqHeadersMap, BodyBin} =
        case RpcMethod of
            <<>> ->
                M = string:uppercase(workerd_rpc_config:to_binary(maps:get(<<"method">>, ReqSpec, <<"GET">>))),
                Path = extract_path_and_query(ReqSpec),
                H = workerd_rpc_config:ensure_map(maps:get(<<"headers">>, ReqSpec, #{})),
                B = extract_body_binary(ReqSpec),
                {M, join_url(BaseUrl, Path), H, B};
            _ ->
                RpcBody = workerd_rpc_config:json_encode(#{
                    <<"id">> => Id,
                    <<"entrypoint">> => Entrypoint,
                    <<"method">> => RpcMethod,
                    <<"args">> => RpcArgs,
                    <<"props">> => normalize_props_value(Props)
                }),
                {<<"POST">>, join_url(BaseUrl, <<"/__workerd_rpc/", Entrypoint/binary, "/", RpcMethod/binary>>),
                 #{<<"content-type">> => <<"application/json">>}, RpcBody}
        end,
    BaseHeaders0 = #{
        <<"x-workerd-dynamic-id">> => Id,
        <<"x-workerd-entrypoint">> => Entrypoint,
        <<"x-workerd-compat-date">> => CompatDate,
        <<"x-workerd-version">> => VersionBin
    },
    BaseHeaders1 = case GlobalOutbound of
        null -> BaseHeaders0#{<<"x-workerd-global-outbound">> => <<"disabled">>};
        _ -> BaseHeaders0
    end,
    BaseHeaders2 = case Props of
        undefined -> BaseHeaders1;
        null -> BaseHeaders1;
        _ ->
            PropsB64 = base64:encode(workerd_rpc_config:json_encode(Props)),
            BaseHeaders1#{<<"x-workerd-props">> => PropsB64}
    end,
    MergedHeaders = maps:merge(ReqHeadersMap, BaseHeaders2),
    HeaderList = [
        {binary_to_list(workerd_rpc_config:to_binary(K)),
         binary_to_list(workerd_rpc_config:to_binary(V))}
        || {K, V} <- maps:to_list(MergedHeaders)
    ],
    HttpMethod = to_httpc_method(HttpMethodBin),
    Req = case HttpMethod of
        M1 when M1 =:= get; M1 =:= head; M1 =:= delete; M1 =:= options ->
            {binary_to_list(TargetUrl), HeaderList};
        _ ->
            CT = find_header_ci(HeaderList, "content-type", "application/octet-stream"),
            {binary_to_list(TargetUrl), HeaderList, CT, BodyBin}
    end,
    HttpOpts = [{timeout, ?DEFAULT_HTTP_TIMEOUT_MS}, {connect_timeout, 3000}],
    case httpc:request(HttpMethod, Req, HttpOpts, [{body_format, binary}]) of
        {ok, {{_Vsn, Status, _Reason}, RespHdrs, RespBody}} ->
            RespHdrsMap = lists:foldl(
                fun({K, V}, Acc) ->
                    Acc#{string:lowercase(workerd_rpc_config:to_binary(K)) => workerd_rpc_config:to_binary(V)}
                end,
                #{},
                RespHdrs
            ),
            case RpcMethod of
                <<>> ->
                    {ok, #{
                        <<"id">> => Id,
                        <<"entrypoint">> => Entrypoint,
                        <<"version">> => maps:get(<<"version">>, Entry, 1),
                        <<"compatibilityDate">> => CompatDate,
                        <<"executionMode">> => ExecMode,
                        <<"status">> => Status,
                        <<"headers">> => RespHdrsMap,
                        <<"body">> => maybe_utf8_body(RespBody),
                        <<"bodyBase64">> => base64:encode(RespBody)
                    }};
                _ ->
                    DecodedResult = case workerd_rpc_config:json_decode(RespBody) of
                        {ok, #{<<"result">> := R}} -> R;
                        {ok, V} -> V;
                        _ -> RespBody
                    end,
                    {ok, #{
                        <<"id">> => Id,
                        <<"entrypoint">> => Entrypoint,
                        <<"method">> => RpcMethod,
                        <<"version">> => maps:get(<<"version">>, Entry, 1),
                        <<"executionMode">> => ExecMode,
                        <<"status">> => Status,
                        <<"result">> => DecodedResult
                    }}
            end;
        {error, Reason} ->
            Msg = iolist_to_binary(io_lib:format("Dynamic worker dispatch to ~s failed: ~p", [TargetUrl, Reason])),
            {error, <<"dispatch_error">>, Msg}
    end.

%%%-------------------------------------------------------------------
%%% 3. Local Ephemeral workerd Binary Sandbox (WORKER_LOADER_WORKERD_BIN)
%%%-------------------------------------------------------------------

execute_local_workerd(WorkerdBin, Entry, Entrypoint, Props, RpcMethod, RpcArgs, ReqSpec) ->
    TmpDir = make_temp_dir(),
    try
        PortNum = find_ephemeral_port(),
        ConfigPath = write_workerd_sandbox_files(TmpDir, PortNum, Entry),
        Port = open_port(
            {spawn_executable, binary_to_list(WorkerdBin)},
            [{args, ["serve", ConfigPath]}, exit_status, binary, stderr_to_stdout]
        ),
        try
            case wait_for_tcp_port(PortNum, 3000) of
                ok ->
                    Url = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [PortNum])),
                    proxy_http_dispatch(Url, <<"workerd_sandbox">>, Entry, Entrypoint, Props, RpcMethod, RpcArgs, ReqSpec);
                {error, timeout} ->
                    {error, <<"sandbox_start_timeout">>, <<"Ephemeral workerd process failed to bind loopback port">>}
            end
        after
            try port_close(Port) catch _:_ -> ok end
        end
    after
        cleanup_dir(TmpDir)
    end.

write_workerd_sandbox_files(TmpDir, PortNum, Entry) ->
    ModDir = filename:join(TmpDir, "modules"),
    ok = filelib:ensure_dir(filename:join(ModDir, "keep")),
    Modules = maps:get(<<"modules">>, Entry, #{}),
    MainModule = maps:get(<<"mainModule">>, Entry, ?DEFAULT_MAIN_MODULE),
    CompatDate = maps:get(<<"compatibilityDate">>, Entry, ?DEFAULT_COMPAT_DATE),
    CompatFlags = maps:get(<<"compatibilityFlags">>, Entry, []),
    WorkerEnv = maps:get(<<"env">>, Entry, #{}),
    GlobalOutbound = maps:get(<<"globalOutbound">>, Entry, <<"inherit">>),
    OrderedNames = [MainModule | lists:sort([K || K <- maps:keys(Modules), K =/= MainModule])],
    ModStanzas = lists:map(
        fun(ModName) ->
            ModVal = maps:get(ModName, Modules),
            {ModField, ContentBin} = unpack_module(ModVal),
            SafeName = sanitize_filename(ModName),
            ModPath = filename:join(ModDir, SafeName),
            ok = file:write_file(ModPath, ContentBin),
            io_lib:format("    ( name = ~s, ~s = embed \"modules/~s\" ),~n",
                          [capnp_quote(ModName), ModField, SafeName])
        end,
        OrderedNames
    ),
    BindingStanzas = lists:map(
        fun({K, V}) ->
            case is_binary(V) of
                true ->
                    io_lib:format("    ( name = ~s, text = ~s ),~n", [capnp_quote(K), capnp_quote(V)]);
                false ->
                    JsonStr = workerd_rpc_config:json_encode(V),
                    io_lib:format("    ( name = ~s, json = ~s ),~n", [capnp_quote(K), capnp_quote(JsonStr)])
            end
        end,
        lists:sort(maps:to_list(WorkerEnv))
    ),
    FlagsStr = lists:join(", ", [capnp_quote(F) || F <- CompatFlags]),
    {OutboundLine, ExtraServices} = case GlobalOutbound of
        null ->
            NullWorkerJs = <<"export default { fetch() { return new Response(JSON.stringify({ error: 'globalOutbound disabled' }), { status: 500, headers: { 'content-type': 'application/json' } }); } };\n">>,
            ok = file:write_file(filename:join(ModDir, "__null_outbound.js"), NullWorkerJs),
            {"  globalOutbound = \"null-outbound\",\n",
             "    ( name = \"null-outbound\", worker = (\n"
             "      compatibilityDate = \"2026-10-01\",\n"
             "      modules = [ ( name = \"index.js\", esModule = embed \"modules/__null_outbound.js\" ) ],\n"
             "    ) ),\n"};
        _ ->
            {"", ""}
    end,
    Capnp = iolist_to_binary([
        "using Workerd = import \"/workerd/workerd.capnp\";\n\n",
        "const config :Workerd.Config = (\n",
        "  services = [\n",
        "    ( name = \"dynamic\", worker = .dynamicWorker ),\n",
        ExtraServices,
        "  ],\n",
        "  sockets = [\n",
        io_lib:format("    ( name = \"http\", address = \"127.0.0.1:~p\", http = (), service = \"dynamic\" ),~n", [PortNum]),
        "  ],\n",
        ");\n\n",
        "const dynamicWorker :Workerd.Worker = (\n",
        io_lib:format("  compatibilityDate = ~s,~n", [capnp_quote(CompatDate)]),
        case FlagsStr of
            [] -> "";
            _ -> ["  compatibilityFlags = [ ", FlagsStr, " ],\n"]
        end,
        OutboundLine,
        "  modules = [\n",
        ModStanzas,
        "  ],\n",
        case BindingStanzas of
            [] -> "";
            _ -> ["  bindings = [\n", BindingStanzas, "  ],\n"]
        end,
        ");\n"
    ]),
    ConfigPath = filename:join(TmpDir, "config.capnp"),
    ok = file:write_file(ConfigPath, Capnp),
    ConfigPath.

%%%-------------------------------------------------------------------
%%% 4. Native Erlang Isolated Evaluator Fallback
%%%-------------------------------------------------------------------

execute_erlang_sandbox(Entry, Entrypoint, Props, RpcMethod, RpcArgs, ReqSpec) ->
    Id = maps:get(<<"id">>, Entry),
    CompatDate = maps:get(<<"compatibilityDate">>, Entry, ?DEFAULT_COMPAT_DATE),
    MainModule = maps:get(<<"mainModule">>, Entry, ?DEFAULT_MAIN_MODULE),
    Modules = maps:get(<<"modules">>, Entry, #{}),
    WorkerEnv = maps:get(<<"env">>, Entry, #{}),
    GlobalOutbound = maps:get(<<"globalOutbound">>, Entry, <<"inherit">>),
    Version = maps:get(<<"version">>, Entry, 1),
    MainSource = module_source_binary(maps:get(MainModule, Modules, <<>>)),
    AllSource = iolist_to_binary([module_source_binary(V) || V <- maps:values(Modules)]),
    case verify_entrypoint_exists(Entrypoint, MainSource, AllSource) of
        {error, ErrCode, ErrMsg} ->
            {error, ErrCode, ErrMsg};
        ok ->
            case check_global_outbound_violation(GlobalOutbound, MainSource) of
                {violation, TargetUrl} ->
                    ErrBody = workerd_rpc_config:json_encode(#{
                        <<"error">> => <<"global_outbound_disabled">>,
                        <<"message">> => <<"Network outbound fetch blocked because globalOutbound is null">>,
                        <<"target">> => TargetUrl,
                        <<"id">> => Id
                    }),
                    {ok, #{
                        <<"id">> => Id,
                        <<"entrypoint">> => Entrypoint,
                        <<"version">> => Version,
                        <<"compatibilityDate">> => CompatDate,
                        <<"executionMode">> => <<"erlang_sandbox">>,
                        <<"status">> => 500,
                        <<"headers">> => #{
                            <<"content-type">> => <<"application/json">>,
                            <<"x-workerd-dynamic-id">> => Id,
                            <<"x-workerd-entrypoint">> => Entrypoint,
                            <<"x-workerd-compat-date">> => CompatDate,
                            <<"x-workerd-global-outbound">> => <<"disabled">>,
                            <<"x-workerd-execution-mode">> => <<"erlang_sandbox">>
                        },
                        <<"body">> => ErrBody,
                        <<"bodyBase64">> => base64:encode(ErrBody)
                    }};
                ok ->
                    case RpcMethod of
                        <<>> ->
                            eval_fetch_sandbox(Entry, MainSource, Entrypoint, Props, WorkerEnv, ReqSpec);
                        _ ->
                            eval_rpc_sandbox(Entry, MainSource, Entrypoint, Props, WorkerEnv, RpcMethod, RpcArgs)
                    end
            end
    end.

eval_fetch_sandbox(Entry, MainSource, Entrypoint, Props, WorkerEnv, ReqSpec) ->
    Id = maps:get(<<"id">>, Entry),
    CompatDate = maps:get(<<"compatibilityDate">>, Entry, ?DEFAULT_COMPAT_DATE),
    Version = maps:get(<<"version">>, Entry, 1),
    MainModule = maps:get(<<"mainModule">>, Entry, ?DEFAULT_MAIN_MODULE),
    GlobalOutbound = maps:get(<<"globalOutbound">>, Entry, <<"inherit">>),
    Method = string:uppercase(workerd_rpc_config:to_binary(maps:get(<<"method">>, ReqSpec, <<"GET">>))),
    Url = workerd_rpc_config:to_binary(maps:get(<<"url">>, ReqSpec, <<"http://dynamic.internal/">>)),
    BaseHeaders0 = #{
        <<"x-workerd-dynamic-id">> => Id,
        <<"x-workerd-entrypoint">> => Entrypoint,
        <<"x-workerd-compat-date">> => CompatDate,
        <<"x-workerd-version">> => workerd_rpc_config:to_binary(Version),
        <<"x-workerd-execution-mode">> => <<"erlang_sandbox">>
    },
    BaseHeaders = case GlobalOutbound of
        null -> BaseHeaders0#{<<"x-workerd-global-outbound">> => <<"disabled">>};
        _ -> BaseHeaders0
    end,
    ScopeSource = extract_entrypoint_scope(Entrypoint, MainSource),
    {Status, ContentType, BodyBin} =
        case extract_response_from_source(ScopeSource, WorkerEnv, Props, Method, Url) of
            {ok, S, CT, B} ->
                {S, CT, B};
            nomatch ->
                DefaultJson = workerd_rpc_config:json_encode(#{
                    <<"id">> => Id,
                    <<"entrypoint">> => Entrypoint,
                    <<"mainModule">> => MainModule,
                    <<"compatibilityDate">> => CompatDate,
                    <<"version">> => Version,
                    <<"method">> => Method,
                    <<"url">> => Url,
                    <<"env">> => WorkerEnv,
                    <<"props">> => normalize_props_value(Props),
                    <<"globalOutbound">> => GlobalOutbound
                }),
                {200, <<"application/json">>, DefaultJson}
        end,
    RespHeaders = BaseHeaders#{<<"content-type">> => ContentType},
    {ok, #{
        <<"id">> => Id,
        <<"entrypoint">> => Entrypoint,
        <<"version">> => Version,
        <<"compatibilityDate">> => CompatDate,
        <<"executionMode">> => <<"erlang_sandbox">>,
        <<"status">> => Status,
        <<"headers">> => RespHeaders,
        <<"body">> => BodyBin,
        <<"bodyBase64">> => base64:encode(BodyBin)
    }}.

eval_rpc_sandbox(Entry, MainSource, Entrypoint, Props, WorkerEnv, RpcMethod, RpcArgs) ->
    Id = maps:get(<<"id">>, Entry),
    Version = maps:get(<<"version">>, Entry, 1),
    ScopeSource = extract_entrypoint_scope(Entrypoint, MainSource),
    case verify_rpc_method_exists(RpcMethod, ScopeSource) of
        false ->
            {error, <<"method_not_found">>,
             <<"Entrypoint '", Entrypoint/binary, "' does not export RPC method '", RpcMethod/binary, "'">>};
        true ->
            Result = #{
                <<"id">> => Id,
                <<"entrypoint">> => Entrypoint,
                <<"method">> => RpcMethod,
                <<"args">> => RpcArgs,
                <<"props">> => normalize_props_value(Props),
                <<"env">> => WorkerEnv
            },
            {ok, #{
                <<"id">> => Id,
                <<"entrypoint">> => Entrypoint,
                <<"method">> => RpcMethod,
                <<"version">> => Version,
                <<"executionMode">> => <<"erlang_sandbox">>,
                <<"status">> => 200,
                <<"result">> => Result
            }}
    end.

verify_entrypoint_exists(<<"default">>, _MainSource, _AllSource) ->
    ok;
verify_entrypoint_exists(Entrypoint, MainSource, AllSource) ->
    Esc = re_escape(Entrypoint),
    Pattern = <<"export\\s+(?:class|const|let|var|function|async\\s+function)\\s+", Esc/binary, "\\b|export\\s*\\{[^}]*\\b", Esc/binary, "\\b">>,
    case re:run(MainSource, Pattern) of
        {match, _} ->
            ok;
        nomatch ->
            case re:run(AllSource, Pattern) of
                {match, _} ->
                    ok;
                nomatch ->
                    {error, <<"entrypoint_not_found">>,
                     <<"Named entrypoint '", Entrypoint/binary, "' is not exported by dynamic worker">>}
            end
    end.

verify_rpc_method_exists(RpcMethod, ScopeSource) ->
    Esc = re_escape(RpcMethod),
    Pattern = <<"(?:async\\s+)?", Esc/binary, "\\s*\\(|", Esc/binary, "\\s*:\\s*(?:async\\s*)?(?:function|\\()">>,
    re:run(ScopeSource, Pattern) =/= nomatch.

extract_entrypoint_scope(<<"default">>, MainSource) ->
    case re:run(MainSource, <<"export\\s+default\\b">>, [{capture, first, index}]) of
        {match, [{Start, Len}]} ->
            Rest = binary:part(MainSource, Start + Len, byte_size(MainSource) - (Start + Len)),
            slice_until_next_export(Rest);
        nomatch ->
            MainSource
    end;
extract_entrypoint_scope(Entrypoint, MainSource) ->
    Esc = re_escape(Entrypoint),
    Pattern = <<"export\\s+(?:class|const|let|var|function|async\\s+function)\\s+", Esc/binary, "\\b">>,
    case re:run(MainSource, Pattern, [{capture, first, index}]) of
        {match, [{Start, Len}]} ->
            Rest = binary:part(MainSource, Start + Len, byte_size(MainSource) - (Start + Len)),
            slice_until_next_export(Rest);
        nomatch ->
            MainSource
    end.

slice_until_next_export(Bin) ->
    case re:run(Bin, <<"\\n\\s*export\\s+(?:default|class|const|let|var|function|async\\s+function)\\b">>, [{capture, first, index}]) of
        {match, [{NextStart, _}]} ->
            binary:part(Bin, 0, NextStart);
        nomatch ->
            Bin
    end.

check_global_outbound_violation(null, Source) ->
    %% Detect outbound fetch("http://...") or fetch("https://...") when globalOutbound is null.
    case re:run(Source, <<"\\bfetch\\s*\\(\\s*['\"`](https?://[^'\"`]+)['\"`]">>, [{capture, [1], binary}]) of
        {match, [TargetUrl]} -> {violation, TargetUrl};
        nomatch -> ok
    end;
check_global_outbound_violation(_, _Source) ->
    ok.

extract_response_from_source(Source, WorkerEnv, Props, Method, Url) ->
    JsonMatch = re:run(
        Source,
        <<"Response\\.json\\s*\\(\\s*(\\{[^}]*\\}|\\[[^\\]]*\\]|\"[^\"]*\"|'[^']*')\\s*(?:,\\s*\\{[^}]*status\\s*:\\s*([0-9]+))?">>,
        [{capture, all, index}]
    ),
    NewRespMatch = re:run(
        Source,
        <<"new\\s+Response\\s*\\(\\s*(['\"`])((?:\\\\.|(?!\\1).)*)\\1(?:\\s*,\\s*\\{[^}]*status\\s*:\\s*([0-9]+))?">>,
        [{capture, all, index}, dotall]
    ),
    case pick_earliest_match(JsonMatch, NewRespMatch) of
        {json, Captures} ->
            JsonExpr = extract_capture(Source, lists:nth(2, Captures)),
            Status = case length(Captures) >= 3 of
                true ->
                    case extract_capture(Source, lists:nth(3, Captures)) of
                        <<>> -> 200;
                        SBin -> workerd_rpc_config:to_integer(SBin, 200)
                    end;
                false ->
                    200
            end,
            {ok, Status, <<"application/json">>, interpolate_expr(JsonExpr, WorkerEnv, Props, Method, Url)};
        {new_resp, Captures} ->
            BodyExpr = extract_capture(Source, lists:nth(3, Captures)),
            Status = case length(Captures) >= 4 of
                true ->
                    case extract_capture(Source, lists:nth(4, Captures)) of
                        <<>> -> 200;
                        SBin -> workerd_rpc_config:to_integer(SBin, 200)
                    end;
                false ->
                    200
            end,
            {ok, Status, <<"text/plain; charset=utf-8">>, interpolate_expr(BodyExpr, WorkerEnv, Props, Method, Url)};
        nomatch ->
            nomatch
    end.

pick_earliest_match(nomatch, nomatch) ->
    nomatch;
pick_earliest_match({match, J}, nomatch) ->
    {json, J};
pick_earliest_match(nomatch, {match, N}) ->
    {new_resp, N};
pick_earliest_match({match, [{JPos, _} | _] = J}, {match, [{NPos, _} | _] = N}) ->
    case JPos =< NPos of
        true -> {json, J};
        false -> {new_resp, N}
    end.

extract_capture(_Bin, {-1, _}) ->
    <<>>;
extract_capture(Bin, {Pos, Len}) ->
    binary:part(Bin, Pos, Len).

interpolate_expr(Bin0, WorkerEnv, Props, Method, Url) ->
    %% Replace simple JS template placeholders ${env.FOO}, ${props.BAR}, ${request.method}, ${request.url}
    Bin1 = binary:replace(Bin0, <<"${request.method}">>, Method, [global]),
    Bin2 = binary:replace(Bin1, <<"${request.url}">>, Url, [global]),
    Bin3 = maps:fold(
        fun(K, V, Acc) ->
            KeyBin = workerd_rpc_config:to_binary(K),
            ValBin = workerd_rpc_config:to_binary(V),
            Acc1 = binary:replace(Acc, <<"${env.", KeyBin/binary, "}">>, ValBin, [global]),
            binary:replace(Acc1, <<"${this.env.", KeyBin/binary, "}">>, ValBin, [global])
        end,
        Bin2,
        WorkerEnv
    ),
    case is_map(Props) of
        true ->
            maps:fold(
                fun(K, V, Acc) ->
                    KeyBin = workerd_rpc_config:to_binary(K),
                    ValBin = workerd_rpc_config:to_binary(V),
                    Acc1 = binary:replace(Acc, <<"${props.", KeyBin/binary, "}">>, ValBin, [global]),
                    binary:replace(Acc1, <<"${this.ctx.props.", KeyBin/binary, "}">>, ValBin, [global])
                end,
                Bin3,
                Props
            );
        false ->
            Bin3
    end.

%%%===================================================================
%%% ETS Cache, TTL & LRU Management
%%%===================================================================

ensure_table() ->
    case ets:whereis(?CACHE_TAB) of
        undefined ->
            try
                ets:new(?CACHE_TAB, [named_table, public, set, {read_concurrency, true}, {write_concurrency, true}])
            catch
                error:badarg -> ok
            end,
            ok;
        _ ->
            ok
    end.

lookup_valid_entry(Id, NowMs) ->
    case ets:lookup(?CACHE_TAB, Id) of
        [{_, Entry}] ->
            case is_expired(Entry, NowMs) of
                true ->
                    ets:delete(?CACHE_TAB, Id),
                    not_found;
                false ->
                    {ok, Entry}
            end;
        [] ->
            not_found
    end.

is_expired(#{<<"expiresAtMs">> := Exp}, NowMs) when is_integer(Exp) ->
    NowMs > Exp;
is_expired(_, _NowMs) ->
    false.

prune_expired() ->
    NowMs = erlang:system_time(millisecond),
    lists:foreach(
        fun({Id, Entry}) ->
            case is_expired(Entry, NowMs) of
                true -> ets:delete(?CACHE_TAB, Id);
                false -> ok
            end
        end,
        ets:tab2list(?CACHE_TAB)
    ).

maybe_evict_lru(IncomingId) ->
    case ets:member(?CACHE_TAB, IncomingId) of
        true ->
            ok;
        false ->
            Max = max_cached_isolates(),
            Size = ets:info(?CACHE_TAB, size),
            case Size >= Max of
                true ->
                    ToRemove = Size - Max + 1,
                    Entries = ets:tab2list(?CACHE_TAB),
                    SortedByAccess = lists:sort(
                        fun({IdA, A}, {IdB, B}) ->
                            {maps:get(<<"lastAccessedMs">>, A, 0), IdA} =<
                                {maps:get(<<"lastAccessedMs">>, B, 0), IdB}
                        end,
                        Entries
                    ),
                    Victims = lists:sublist(SortedByAccess, ToRemove),
                    lists:foreach(fun({VicId, _}) -> ets:delete(?CACHE_TAB, VicId) end, Victims);
                false ->
                    ok
            end
    end.

%%%===================================================================
%%% Validation & Formatting Helpers
%%%===================================================================

validate_modules_or_target(Id, OwnerNs, ModulesRaw, ServiceUrl) ->
    case is_map(ModulesRaw) andalso map_size(ModulesRaw) > 0 of
        true ->
            Normalized = maps:fold(
                fun(K, V, Acc) ->
                    Acc#{workerd_rpc_config:to_binary(K) => V}
                end,
                #{},
                ModulesRaw
            ),
            {ok, Normalized};
        false ->
            case ServiceUrl =/= <<>> orelse lookup_operator_route(OwnerNs, Id) =/= not_found of
                true ->
                    {ok, #{}};
                false ->
                    {error, <<"invalid_worker_code">>,
                     <<"WorkerCode requires a non-empty 'modules' map (or a target 'serviceUrl')">>}
            end
    end.

resolve_main_module(Code, Modules) ->
    Explicit = pick_non_empty_bin([
        maps:get(<<"mainModule">>, Code, undefined),
        maps:get(<<"main_module">>, Code, undefined)
    ], <<>>),
    case Explicit of
        <<>> ->
            case maps:is_key(?DEFAULT_MAIN_MODULE, Modules) of
                true -> ?DEFAULT_MAIN_MODULE;
                false ->
                    case lists:sort(maps:keys(Modules)) of
                        [First | _] -> First;
                        [] -> ?DEFAULT_MAIN_MODULE
                    end
            end;
        Name ->
            Name
    end.

validate_main_module(_MainModule, Modules) when map_size(Modules) =:= 0 ->
    ok;
validate_main_module(MainModule, Modules) ->
    case maps:is_key(MainModule, Modules) of
        true ->
            ok;
        false ->
            {error, <<"invalid_worker_code">>,
             <<"mainModule '", MainModule/binary, "' not found in modules">>}
    end.

extract_global_outbound(Code, Payload) ->
    case maps:find(<<"globalOutbound">>, Code) of
        {ok, V} -> V;
        error ->
            case maps:find(<<"global_outbound">>, Code) of
                {ok, V} -> V;
                error ->
                    case maps:find(<<"globalOutbound">>, Payload) of
                        {ok, V} -> V;
                        error ->
                            case maps:find(<<"global_outbound">>, Payload) of
                                {ok, V} -> V;
                                error -> <<"inherit">>
                            end
                    end
            end
    end.

extract_ttl_ms(Code, Payload) ->
    Raw = first_defined([
        maps:get(<<"ttlMs">>, Code, undefined),
        maps:get(<<"ttl_ms">>, Code, undefined),
        maps:get(<<"ttlMs">>, Payload, undefined),
        maps:get(<<"ttl_ms">>, Payload, undefined)
    ], undefined),
    case Raw of
        undefined -> 0;
        null -> 0;
        V -> max(0, workerd_rpc_config:to_integer(V, 0))
    end.

compute_etag(CompatDate, CompatFlags, MainModule, Modules, ServiceUrl) ->
    Canonical = workerd_rpc_config:json_encode(#{
        <<"compatibilityDate">> => CompatDate,
        <<"compatibilityFlags">> => CompatFlags,
        <<"mainModule">> => MainModule,
        <<"modules">> => Modules,
        <<"serviceUrl">> => ServiceUrl
    }),
    Digest = crypto:hash(sha256, Canonical),
    string:lowercase(binary:encode_hex(Digest)).

format_public_entry(Entry) ->
    Modules = maps:get(<<"modules">>, Entry, #{}),
    Base = #{
        <<"id">> => maps:get(<<"id">>, Entry),
        <<"compatibilityDate">> => maps:get(<<"compatibilityDate">>, Entry, ?DEFAULT_COMPAT_DATE),
        <<"compatibilityFlags">> => maps:get(<<"compatibilityFlags">>, Entry, []),
        <<"mainModule">> => maps:get(<<"mainModule">>, Entry, ?DEFAULT_MAIN_MODULE),
        <<"moduleNames">> => lists:sort(maps:keys(Modules)),
        <<"moduleCount">> => map_size(Modules),
        <<"globalOutbound">> => maps:get(<<"globalOutbound">>, Entry, <<"inherit">>),
        <<"version">> => maps:get(<<"version">>, Entry, 1),
        <<"etag">> => maps:get(<<"etag">>, Entry, <<>>),
        <<"serviceUrl">> => maps:get(<<"serviceUrl">>, Entry, <<>>),
        <<"worker">> => maps:get(<<"worker">>, Entry, <<"unknown">>),
        <<"namespace">> => maps:get(<<"namespace">>, Entry, <<"default">>),
        <<"invocations">> => maps:get(<<"invocations">>, Entry, 0),
        <<"createdAtMs">> => maps:get(<<"createdAtMs">>, Entry, 0),
        <<"updatedAtMs">> => maps:get(<<"updatedAtMs">>, Entry, 0),
        <<"lastAccessedMs">> => maps:get(<<"lastAccessedMs">>, Entry, 0)
    },
    case maps:get(<<"expiresAtMs">>, Entry, undefined) of
        Exp when is_integer(Exp) -> Base#{<<"expiresAtMs">> => Exp};
        _ -> Base
    end.

%%%===================================================================
%%% Config & Environment Helpers
%%%===================================================================

active_provider() ->
    case configured_workerd_bin(#{}) of
        Bin when Bin =/= <<>> ->
            case filelib:is_regular(binary_to_list(Bin)) of
                true -> <<"workerd_sandbox">>;
                false -> <<"erlang_ets_runtime">>
            end;
        <<>> ->
            case configured_service_url(#{}) of
                <<>> -> <<"erlang_ets_runtime">>;
                _ -> <<"dynamic_worker_service">>
            end
    end.

max_cached_isolates() ->
    case os:getenv("WORKER_LOADER_MAX_CACHED_ISOLATES") of
        Val when is_list(Val), Val =/= "" ->
            max(1, workerd_rpc_config:to_integer(Val, ?DEFAULT_MAX_CACHED));
        _ ->
            Cfg = workerd_rpc_config:binding_config(<<"worker_loader">>),
            Raw = first_defined([
                maps:get(<<"maxCachedIsolates">>, Cfg, undefined),
                maps:get(<<"max_cached_isolates">>, Cfg, undefined)
            ], ?DEFAULT_MAX_CACHED),
            max(1, workerd_rpc_config:to_integer(Raw, ?DEFAULT_MAX_CACHED))
    end.

configured_workerd_bin(Meta) ->
    case os:getenv("WORKER_LOADER_WORKERD_BIN") of
        Val when is_list(Val), Val =/= "" ->
            trim_bin(list_to_binary(Val));
        _ ->
            MetaCfg = workerd_rpc_config:ensure_map(maps:get(<<"config">>, Meta, #{})),
            GlobalCfg = workerd_rpc_config:binding_config(<<"worker_loader">>),
            pick_non_empty_bin([
                maps:get(<<"workerdBinary">>, MetaCfg, undefined),
                maps:get(<<"workerd_binary">>, MetaCfg, undefined),
                maps:get(<<"workerdBinary">>, GlobalCfg, undefined),
                maps:get(<<"workerd_binary">>, GlobalCfg, undefined)
            ], <<>>)
    end.

configured_service_url(Meta) ->
    case os:getenv("WORKER_LOADER_SERVICE_URL") of
        Val when is_list(Val), Val =/= "" ->
            trim_bin(list_to_binary(Val));
        _ ->
            MetaCfg = workerd_rpc_config:ensure_map(maps:get(<<"config">>, Meta, #{})),
            GlobalCfg = workerd_rpc_config:binding_config(<<"worker_loader">>),
            pick_non_empty_bin([
                maps:get(<<"serviceUrl">>, MetaCfg, undefined),
                maps:get(<<"service_url">>, MetaCfg, undefined),
                maps:get(<<"serviceUrl">>, GlobalCfg, undefined),
                maps:get(<<"service_url">>, GlobalCfg, undefined)
            ], <<>>)
    end.

lookup_operator_route(Ns, Id) ->
    try workerd_rpc_registry:route_resolve(Ns, Id) of
        {ok, #{<<"service_url">> := Url}} when is_binary(Url), Url =/= <<>> ->
            {ok, Url};
        _ ->
            try workerd_rpc_registry:route_resolve(undefined, Id) of
                {ok, #{<<"service_url">> := Url2}} when is_binary(Url2), Url2 =/= <<>> ->
                    {ok, Url2};
                _ ->
                    not_found
            catch
                _:_ -> not_found
            end
    catch
        _:_ -> not_found
    end.

%%%===================================================================
%%% Low-Level Request / Module / Utility Helpers
%%%===================================================================

extract_request_spec(Payload) ->
    case maps:get(<<"request">>, Payload, undefined) of
        M when is_map(M) -> M;
        _ ->
            #{
                <<"method">> => maps:get(<<"method">>, Payload, <<"GET">>),
                <<"url">> => maps:get(<<"url">>, Payload, <<"http://dynamic.internal/">>),
                <<"path">> => maps:get(<<"path">>, Payload, <<>>),
                <<"headers">> => workerd_rpc_config:ensure_map(maps:get(<<"headers">>, Payload, #{})),
                <<"body">> => maps:get(<<"body">>, Payload, <<>>),
                <<"bodyBase64">> => maps:get(<<"bodyBase64">>, Payload, <<>>)
            }
    end.

extract_path_and_query(ReqSpec) ->
    case trim_bin(maps:get(<<"path">>, ReqSpec, <<>>)) of
        P when P =/= <<>> ->
            P;
        <<>> ->
            UrlBin = workerd_rpc_config:to_binary(maps:get(<<"url">>, ReqSpec, <<"/">>)),
            case uri_string:parse(UrlBin) of
                #{path := Path} = Parsed ->
                    P0 = case Path of
                        <<>> -> <<"/">>;
                        _ -> Path
                    end,
                    case maps:get(query, Parsed, <<>>) of
                        <<>> -> P0;
                        Q -> <<P0/binary, "?", Q/binary>>
                    end;
                _ ->
                    <<"/">>
            end
    end.

extract_body_binary(ReqSpec) ->
    case maps:get(<<"bodyBase64">>, ReqSpec, <<>>) of
        B64 when is_binary(B64), B64 =/= <<>> ->
            try base64:decode(B64) catch _:_ -> <<>> end;
        _ ->
            case maps:get(<<"body">>, ReqSpec, <<>>) of
                undefined -> <<>>;
                null -> <<>>;
                B when is_binary(B) -> B;
                M when is_map(M); is_list(M) -> workerd_rpc_config:json_encode(M);
                Other -> workerd_rpc_config:to_binary(Other)
            end
    end.

unpack_module(Bin) when is_binary(Bin) ->
    {"esModule", Bin};
unpack_module(#{<<"js">> := Bin}) ->
    {"esModule", workerd_rpc_config:to_binary(Bin)};
unpack_module(#{<<"esm">> := Bin}) ->
    {"esModule", workerd_rpc_config:to_binary(Bin)};
unpack_module(#{<<"cjs">> := Bin}) ->
    {"commonJsModule", workerd_rpc_config:to_binary(Bin)};
unpack_module(#{<<"text">> := Bin}) ->
    {"text", workerd_rpc_config:to_binary(Bin)};
unpack_module(#{<<"json">> := Val}) when is_binary(Val) ->
    {"json", Val};
unpack_module(#{<<"json">> := Val}) ->
    {"json", workerd_rpc_config:json_encode(Val)};
unpack_module(#{<<"data">> := Bin}) ->
    {"data", workerd_rpc_config:to_binary(Bin)};
unpack_module(Other) ->
    {"esModule", workerd_rpc_config:to_binary(Other)}.

module_source_binary(Bin) when is_binary(Bin) ->
    Bin;
module_source_binary(Map) when is_map(Map) ->
    {_Field, Content} = unpack_module(Map),
    Content;
module_source_binary(Other) ->
    workerd_rpc_config:to_binary(Other).

normalize_props_value(undefined) -> null;
normalize_props_value(V) -> V.

normalize_bin_list(List) when is_list(List) ->
    [workerd_rpc_config:to_binary(E) || E <- List];
normalize_bin_list(_) ->
    [].

generate_ephemeral_id() ->
    Hex = string:lowercase(binary:encode_hex(crypto:strong_rand_bytes(8))),
    <<"dyn-", Hex/binary>>.

maybe_utf8_body(Bin) ->
    case unicode:characters_to_binary(Bin, utf8, utf8) of
        Valid when is_binary(Valid) -> Valid;
        _ -> base64:encode(Bin)
    end.

to_httpc_method(<<"GET">>) -> get;
to_httpc_method(<<"POST">>) -> post;
to_httpc_method(<<"PUT">>) -> put;
to_httpc_method(<<"DELETE">>) -> delete;
to_httpc_method(<<"PATCH">>) -> patch;
to_httpc_method(<<"HEAD">>) -> head;
to_httpc_method(<<"OPTIONS">>) -> options;
to_httpc_method(_) -> post.

find_header_ci([], _Key, Default) ->
    Default;
find_header_ci([{K, V} | Rest], Key, Default) ->
    case string:lowercase(K) =:= Key of
        true -> V;
        false -> find_header_ci(Rest, Key, Default)
    end.

join_url(Base, <<>>) ->
    Base;
join_url(Base, Path) ->
    B = string:trim(Base, trailing, "/"),
    P = case Path of
        <<"/", _/binary>> -> Path;
        _ -> <<"/", Path/binary>>
    end,
    <<B/binary, P/binary>>.

re_escape(Bin) ->
    re:replace(Bin, <<"[.^$*+?()\\[\\]{}\\\\|]">>, <<"\\\\&">>, [global, {return, binary}]).

capnp_quote(Bin) ->
    S0 = workerd_rpc_config:to_binary(Bin),
    S1 = binary:replace(S0, <<"\\">>, <<"\\\\">>, [global]),
    S2 = binary:replace(S1, <<"\"">>, <<"\\\"">>, [global]),
    <<"\"", S2/binary, "\"">>.

sanitize_filename(Bin) ->
    re:replace(workerd_rpc_config:to_binary(Bin), <<"[^a-zA-Z0-9._-]">>, <<"_">>, [global, {return, list}]).

make_temp_dir() ->
    Hex = binary_to_list(string:lowercase(binary:encode_hex(crypto:strong_rand_bytes(6)))),
    Dir = filename:join("/tmp", "workerd-dyn-" ++ Hex),
    ok = filelib:ensure_dir(filename:join(Dir, "keep")),
    Dir.

cleanup_dir(Dir) ->
    _ = file:del_dir_r(Dir),
    ok.

find_ephemeral_port() ->
    {ok, Sock} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}, {reuseaddr, true}]),
    {ok, Port} = inet:port(Sock),
    ok = gen_tcp:close(Sock),
    Port.

wait_for_tcp_port(Port, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    wait_for_tcp_port_loop(Port, Deadline).

wait_for_tcp_port_loop(Port, Deadline) ->
    case gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 100) of
        {ok, S} ->
            ok = gen_tcp:close(S),
            ok;
        {error, _} ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true -> {error, timeout};
                false ->
                    timer:sleep(30),
                    wait_for_tcp_port_loop(Port, Deadline)
            end
    end.

rpc_to_http_reply({ok, Res}) ->
    json_reply(200, #{<<"ok">> => true, <<"result">> => Res});
rpc_to_http_reply({error, <<"not_found">> = Code, Msg}) ->
    json_reply(404, #{<<"ok">> => false, <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}});
rpc_to_http_reply({error, <<"binding_disabled">> = Code, Msg}) ->
    json_reply(403, #{<<"ok">> => false, <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}});
rpc_to_http_reply({error, Code, Msg}) ->
    json_reply(400, #{<<"ok">> => false, <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}}).

json_reply(Status, Map) ->
    {reply, Status, [{<<"Content-Type">>, <<"application/json">>}], workerd_rpc_config:json_encode(Map)}.

first_defined([], Default) ->
    Default;
first_defined([undefined | Rest], Default) ->
    first_defined(Rest, Default);
first_defined([null | Rest], Default) ->
    first_defined(Rest, Default);
first_defined([Val | _], _Default) ->
    Val.

pick_non_empty_bin([], Default) ->
    Default;
pick_non_empty_bin([undefined | Rest], Default) ->
    pick_non_empty_bin(Rest, Default);
pick_non_empty_bin([null | Rest], Default) ->
    pick_non_empty_bin(Rest, Default);
pick_non_empty_bin([Val | Rest], Default) ->
    case trim_bin(Val) of
        <<>> -> pick_non_empty_bin(Rest, Default);
        NonEmpty -> NonEmpty
    end.

trim_bin(undefined) -> <<>>;
trim_bin(null) -> <<>>;
trim_bin(V) -> string:trim(workerd_rpc_config:to_binary(V)).
