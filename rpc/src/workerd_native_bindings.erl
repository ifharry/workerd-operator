-module(workerd_native_bindings).
-behaviour(gen_server).

-export([
    start_link/0,
    catalog/0,
    catalog/1,
    get_binding/1,
    is_enabled/1,
    invoke/4,
    handle_http/6,
    refresh/0,
    record_usage/1,
    usage_count/1,
    canonical_keys/0
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-define(PLUGINS_TAB, workerd_native_plugins).
-define(USAGE_TAB, workerd_native_usage).
-define(DEFAULT_TIMEOUT_MS, 30000).

-record(state, {
    initialized_mods :: #{atom() => true}
}).

%%%===================================================================
%%% Public API
%%%===================================================================

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

catalog() ->
    catalog(#{}).

catalog(Opts) when is_map(Opts) ->
    CategoryFilter = norm_filter(maps:get(<<"category">>, Opts, maps:get(category, Opts, <<>>))),
    OnlyEnabled = maps:get(<<"only_enabled">>, Opts, maps:get(only_enabled, Opts, false)) =:= true orelse
                  maps:get(<<"only_enabled">>, Opts, <<>>) =:= <<"true">>,
    Raw = case ets:whereis(?PLUGINS_TAB) of
        undefined -> [format_catalog_entry(E) || E <- official_bindings_seed()];
        _ -> [format_catalog_entry(E) || {_Key, E} <- ets:tab2list(?PLUGINS_TAB)]
    end,
    Filtered1 = case CategoryFilter of
        <<>> -> Raw;
        Cat ->
            LowCat = string:lowercase(Cat),
            [E || E <- Raw, string:lowercase(maps:get(<<"category">>, E, <<>>)) =:= LowCat]
    end,
    Filtered2 = case OnlyEnabled of
        true -> [E || E <- Filtered1, maps:get(<<"enabled">>, E, true) =:= true];
        false -> Filtered1
    end,
    lists:sort(
        fun(A, B) -> maps:get(<<"key">>, A, <<>>) =< maps:get(<<"key">>, B, <<>>) end,
        Filtered2
    ).

get_binding(KeyOrType) ->
    case lookup_entry(KeyOrType) of
        {ok, Entry} -> {ok, format_catalog_entry(Entry)};
        not_found -> {error, not_found}
    end.

is_enabled(KeyOrType) ->
    case lookup_entry(KeyOrType) of
        {ok, #{<<"key">> := Key, <<"default_enabled">> := Default}} ->
            workerd_rpc_config:is_binding_enabled(Key, Default);
        not_found ->
            KeyBin = norm_key(KeyOrType),
            workerd_rpc_config:is_binding_enabled(KeyBin, true)
    end.

invoke(KeyOrType, Op, Payload, Meta) ->
    KeyBin = norm_key(KeyOrType),
    OpBin = workerd_rpc_config:to_binary(Op),
    PayloadMap = workerd_rpc_config:ensure_map(Payload),
    MetaMap = workerd_rpc_config:ensure_map(Meta),
    case lookup_entry(KeyBin) of
        not_found ->
            case workerd_rpc_config:is_binding_enabled(KeyBin, true) of
                false ->
                    disabled_error(KeyBin);
                true ->
                    {error, <<"binding_not_found">>, <<"Unknown native binding: ", KeyBin/binary>>}
            end;
        {ok, #{<<"key">> := CanonicalKey, <<"default_enabled">> := DefaultEnabled} = Entry} ->
            case workerd_rpc_config:is_binding_enabled(CanonicalKey, DefaultEnabled) of
                false ->
                    disabled_error(CanonicalKey);
                true ->
                    EnrichedMeta = MetaMap#{
                        <<"key">> => CanonicalKey,
                        <<"op">> => OpBin,
                        <<"config">> => workerd_rpc_config:binding_config(CanonicalKey)
                    },
                    case maps:get(<<"module">>, Entry, undefined) of
                        Mod when is_atom(Mod), Mod =/= undefined ->
                            record_usage(CanonicalKey),
                            TimeoutMs = timeout_for_binding(CanonicalKey),
                            execute_plugin_rpc(Mod, OpBin, PayloadMap, EnrichedMeta, TimeoutMs);
                        _ ->
                            case maps:get(<<"builtin_core">>, Entry, false) of
                                true ->
                                    record_usage(CanonicalKey),
                                    dispatch_core_binding(CanonicalKey, OpBin, PayloadMap, EnrichedMeta);
                                false ->
                                    {error, <<"binding_not_implemented">>,
                                     <<"Native binding plugin for '", CanonicalKey/binary, "' is not loaded">>}
                            end
                    end
            end
    end.

handle_http(KeyOrType, Method, SubPath, Headers, Body, Meta) ->
    KeyBin = norm_key(KeyOrType),
    MetaMap = workerd_rpc_config:ensure_map(Meta),
    case lookup_entry(KeyBin) of
        not_found ->
            case workerd_rpc_config:is_binding_enabled(KeyBin, true) of
                false ->
                    disabled_http_reply(KeyBin);
                true ->
                    http_error_reply(404, <<"binding_not_found">>, <<"Unknown native binding: ", KeyBin/binary>>)
            end;
        {ok, #{<<"key">> := CanonicalKey, <<"default_enabled">> := DefaultEnabled} = Entry} ->
            case workerd_rpc_config:is_binding_enabled(CanonicalKey, DefaultEnabled) of
                false ->
                    disabled_http_reply(CanonicalKey);
                true ->
                    EnrichedMeta = MetaMap#{
                        <<"key">> => CanonicalKey,
                        <<"config">> => workerd_rpc_config:binding_config(CanonicalKey)
                    },
                    Mod = maps:get(<<"module">>, Entry, undefined),
                    HasCustomHttp = is_atom(Mod) andalso Mod =/= undefined andalso
                                    erlang:function_exported(Mod, handle_http, 5),
                    case {Method, SubPath, HasCustomHttp} of
                        {<<"POST">>, [Op], true} ->
                            case decode_json_object_if_json(Headers, Body) of
                                {ok, PayloadMap} ->
                                    rpc_result_to_http(invoke(CanonicalKey, Op, PayloadMap, EnrichedMeta));
                                not_json ->
                                    record_usage(CanonicalKey),
                                    execute_plugin_http(Mod, Method, SubPath, Headers, Body, EnrichedMeta, timeout_for_binding(CanonicalKey))
                            end;
                        {<<"POST">>, [Op], false} ->
                            case decode_json_object_strict(Body) of
                                {ok, PayloadMap} ->
                                    rpc_result_to_http(invoke(CanonicalKey, Op, PayloadMap, EnrichedMeta));
                                error ->
                                    http_error_reply(400, <<"invalid_json">>, <<"Expected JSON object payload">>)
                            end;
                        {_, _, true} ->
                            record_usage(CanonicalKey),
                            execute_plugin_http(Mod, Method, SubPath, Headers, Body, EnrichedMeta, timeout_for_binding(CanonicalKey));
                        {_, _, false} ->
                            case maps:get(<<"implemented">>, Entry, false) of
                                false ->
                                    http_error_reply(501, <<"binding_not_implemented">>,
                                        <<"Native binding plugin for '", CanonicalKey/binary, "' is not loaded">>);
                                true ->
                                    http_error_reply(405, <<"method_not_allowed">>,
                                        <<"Use POST /rpc/v1/native/", CanonicalKey/binary, "/:op for this binding">>)
                            end
                    end
            end
    end.

refresh() ->
    gen_server:call(?MODULE, refresh).

record_usage(Key) ->
    KeyBin = norm_key(Key),
    case ets:whereis(?USAGE_TAB) of
        undefined -> ok;
        _ ->
            _ = ets:update_counter(?USAGE_TAB, KeyBin, {2, 1}, {KeyBin, 0}),
            ok
    end.

usage_count(Key) ->
    KeyBin = norm_key(Key),
    case ets:whereis(?USAGE_TAB) of
        undefined -> 0;
        _ ->
            case ets:lookup(?USAGE_TAB, KeyBin) of
                [{_, Count}] -> Count;
                [] -> 0
            end
    end.

canonical_keys() ->
    [maps:get(<<"key">>, E) || E <- official_bindings_seed()].

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init([]) ->
    ets:new(?PLUGINS_TAB, [named_table, set, protected, {read_concurrency, true}]),
    ets:new(?USAGE_TAB, [named_table, set, public, {write_concurrency, true}, {read_concurrency, true}]),
    seed_official_bindings(),
    InitMods = discover_and_register_plugins(#{}),
    {ok, #state{initialized_mods = InitMods}}.

handle_call(refresh, _From, #state{initialized_mods = InitMods0} = State) ->
    InitMods1 = discover_and_register_plugins(InitMods0),
    {reply, {ok, length(catalog())}, State#state{initialized_mods = InitMods1}};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

%%%===================================================================
%%% Plugin Auto-Discovery & Registration
%%%===================================================================

seed_official_bindings() ->
    lists:foreach(
        fun(Entry) ->
            Key = maps:get(<<"key">>, Entry),
            ets:insert(?PLUGINS_TAB, {Key, Entry})
        end,
        official_bindings_seed()
    ).

discover_and_register_plugins(InitMods0) ->
    CandidateMods = find_binding_plugin_modules(),
    lists:foldl(
        fun(Mod, InitAcc) ->
            register_plugin_module(Mod, InitAcc)
        end,
        InitMods0,
        CandidateMods
    ).

find_binding_plugin_modules() ->
    FromLoaded = [
        Mod || {Mod, _File} <- code:all_loaded(),
        is_plugin_module_name(atom_to_list(Mod))
    ],
    FromPaths = lists:flatmap(
        fun(Dir) ->
            case file:list_dir(Dir) of
                {ok, Files} ->
                    [
                        list_to_atom(lists:sublist(F, length(F) - 5))
                        || F <- Files,
                        lists:suffix(".beam", F),
                        is_plugin_module_name(lists:sublist(F, length(F) - 5))
                    ];
                _ ->
                    []
            end
        end,
        code:get_path()
    ),
    lists:usort(FromLoaded ++ FromPaths).

is_plugin_module_name(Name) ->
    lists:prefix("workerd_binding_", Name) andalso
        not lists:suffix("_tests", Name) andalso
        not lists:suffix("_test", Name).

register_plugin_module(Mod, InitAcc) ->
    case code:ensure_loaded(Mod) of
        {module, Mod} ->
            case erlang:function_exported(Mod, info, 0) andalso
                 erlang:function_exported(Mod, handle_rpc, 3) of
                true ->
                    try Mod:info() of
                        Info when is_map(Info) ->
                            Key = norm_key(maps:get(key, Info, maps:get(<<"key">>, Info, <<>>))),
                            case Key of
                                <<>> ->
                                    InitAcc;
                                _ ->
                                    Existing = case ets:lookup(?PLUGINS_TAB, Key) of
                                        [{_, E}] -> E;
                                        [] -> #{}
                                    end,
                                    Merged = merge_plugin_info(Key, Mod, Existing, Info),
                                    ets:insert(?PLUGINS_TAB, {Key, Merged}),
                                    maybe_init_plugin(Mod, Key, InitAcc)
                            end;
                        _ ->
                            InitAcc
                    catch
                        _:_ ->
                            InitAcc
                    end;
                false ->
                    InitAcc
            end;
        _ ->
            InitAcc
    end.

maybe_init_plugin(Mod, Key, InitAcc) ->
    case maps:is_key(Mod, InitAcc) of
        true ->
            InitAcc;
        false ->
            case erlang:function_exported(Mod, init, 1) of
                true ->
                    Cfg = workerd_rpc_config:binding_config(Key),
                    try Mod:init(Cfg) of
                        ok -> InitAcc#{Mod => true};
                        {ok, _} -> InitAcc#{Mod => true};
                        _ -> InitAcc#{Mod => true}
                    catch
                        _:_ -> InitAcc
                    end;
                false ->
                    InitAcc#{Mod => true}
            end
    end.

merge_plugin_info(Key, Mod, Existing, Info) ->
    Name = pick_bin(Info, [name, <<"name">>], maps:get(<<"name">>, Existing, Key)),
    Category = pick_bin(Info, [category, <<"category">>], maps:get(<<"category">>, Existing, <<"Other">>)),
    Desc = pick_bin(Info, [description, <<"description">>], maps:get(<<"description">>, Existing, <<>>)),
    Toml = pick_bin(Info, [toml_block, <<"toml_block">>], maps:get(<<"toml_block">>, Existing, <<>>)),
    Docs = pick_bin(Info, [docs_url, <<"docs_url">>], maps:get(<<"docs_url">>, Existing, <<>>)),
    WranglerTypes = case pick_val(Info, [wrangler_types, <<"wrangler_types">>], undefined) of
        L when is_list(L), L =/= [] -> [workerd_rpc_config:to_binary(T) || T <- L];
        _ -> maps:get(<<"wrangler_types">>, Existing, [Key])
    end,
    Methods = case pick_val(Info, [methods, <<"methods">>], undefined) of
        ML when is_list(ML) -> [workerd_rpc_config:to_binary(M) || M <- ML];
        _ -> maps:get(<<"methods">>, Existing, [])
    end,
    DefaultEnabled = case pick_val(Info, [default_enabled, <<"default_enabled">>], undefined) of
        B when is_boolean(B) -> B;
        _ -> maps:get(<<"default_enabled">>, Existing, true)
    end,
    Backend = pick_bin(Info, [backend, <<"backend">>], <<"erlang_plugin">>),
    ReqDown = pick_val(Info, [requires_downstream, <<"requires_downstream">>], maps:get(<<"requires_downstream">>, Existing, false)),
    DownConf = pick_val(Info, [downstream_configured, <<"downstream_configured">>], maps:get(<<"downstream_configured">>, Existing, false)),
    DownProv = pick_bin(Info, [downstream_provider, <<"downstream_provider">>], maps:get(<<"downstream_provider">>, Existing, <<>>)),
    DownHint = pick_bin(Info, [downstream_hint, <<"downstream_hint">>], maps:get(<<"downstream_hint">>, Existing, <<>>)),
    #{
        <<"key">> => Key,
        <<"name">> => Name,
        <<"category">> => Category,
        <<"description">> => Desc,
        <<"wrangler_types">> => WranglerTypes,
        <<"toml_block">> => Toml,
        <<"docs_url">> => Docs,
        <<"default_enabled">> => DefaultEnabled,
        <<"methods">> => Methods,
        <<"implemented">> => true,
        <<"builtin_core">> => maps:get(<<"builtin_core">>, Existing, false),
        <<"backend">> => Backend,
        <<"requires_downstream">> => ReqDown =:= true,
        <<"downstream_configured">> => DownConf =:= true,
        <<"downstream_provider">> => DownProv,
        <<"downstream_hint">> => DownHint,
        <<"module">> => Mod
    }.

%%%===================================================================
%%% Catalog Formatting & Stats
%%%===================================================================

format_catalog_entry(Entry) ->
    Key = maps:get(<<"key">>, Entry),
    DefaultEnabled = maps:get(<<"default_enabled">>, Entry, true),
    Enabled = workerd_rpc_config:is_binding_enabled(Key, DefaultEnabled),
    WranglerTypes = maps:get(<<"wrangler_types">>, Entry, [Key]),
    PrimaryWranglerType = case WranglerTypes of
        [First | _] -> First;
        [] -> Key
    end,
    Mod = maps:get(<<"module">>, Entry, undefined),
    PluginStats = fetch_binding_stats(Key, Mod),
    ResourceCount = workerd_rpc_config:to_integer(maps:get(<<"resource_count">>, PluginStats, 0), 0),
    WorkerCount = workerd_rpc_config:to_integer(maps:get(<<"worker_count">>, PluginStats, 0), 0),
    Backend = resolve_backend_label(Key, Entry),
    #{
        <<"key">> => Key,
        <<"name">> => maps:get(<<"name">>, Entry, Key),
        <<"category">> => maps:get(<<"category">>, Entry, <<"Other">>),
        <<"description">> => maps:get(<<"description">>, Entry, <<>>),
        <<"wrangler_type">> => PrimaryWranglerType,
        <<"wrangler_types">> => WranglerTypes,
        <<"toml_block">> => maps:get(<<"toml_block">>, Entry, <<>>),
        <<"helm_flag">> => <<"bindings.", Key/binary, ".enabled">>,
        <<"enabled">> => Enabled,
        <<"implemented">> => maps:get(<<"implemented">>, Entry, false),
        <<"backend">> => Backend,
        <<"docs_url">> => maps:get(<<"docs_url">>, Entry, <<>>),
        <<"methods">> => maps:get(<<"methods">>, Entry, []),
        <<"usage_count">> => usage_count(Key),
        <<"worker_count">> => WorkerCount,
        <<"resource_count">> => ResourceCount,
        <<"requires_downstream">> => maps:get(<<"requires_downstream">>, PluginStats, maps:get(<<"requires_downstream">>, Entry, false)),
        <<"downstream_configured">> => maps:get(<<"downstream_configured">>, PluginStats, maps:get(<<"downstream_configured">>, Entry, false)),
        <<"downstream_provider">> => maps:get(<<"downstream_provider">>, PluginStats, maps:get(<<"downstream_provider">>, Entry, <<>>)),
        <<"downstream_hint">> => maps:get(<<"downstream_hint">>, PluginStats, maps:get(<<"downstream_hint">>, Entry, <<>>))
    }.

resolve_backend_label(<<"kv">>, _Entry) -> workerd_rpc_config:kv_backend();
resolve_backend_label(<<"r2">>, _Entry) -> workerd_rpc_config:r2_backend();
resolve_backend_label(<<"d1">>, _Entry) -> workerd_rpc_config:d1_backend();
resolve_backend_label(<<"durable_objects">>, _Entry) -> workerd_rpc_config:do_backend();
resolve_backend_label(<<"queues">>, _Entry) -> workerd_rpc_config:queue_backend();
resolve_backend_label(_Key, Entry) ->
    case maps:get(<<"implemented">>, Entry, false) of
        true -> maps:get(<<"backend">>, Entry, <<"erlang_plugin">>);
        false -> <<"unimplemented">>
    end.

fetch_binding_stats(_Key, Mod) when is_atom(Mod), Mod =/= undefined ->
    case erlang:function_exported(Mod, stats, 0) of
        true ->
            try Mod:stats() of
                M when is_map(M) -> normalize_stats_map(M);
                _ -> #{}
            catch
                _:_ -> #{}
            end;
        false ->
            #{}
    end;
fetch_binding_stats(<<"kv">>, _) ->
    try workerd_rpc_registry:kv_stats() of
        #{<<"entries">> := N} -> #{<<"resource_count">> => N};
        _ -> #{}
    catch _:_ -> #{}
    end;
fetch_binding_stats(<<"r2">>, _) ->
    try length(workerd_rpc_r2:bucket_list()) of
        N -> #{<<"resource_count">> => N}
    catch _:_ -> #{}
    end;
fetch_binding_stats(<<"d1">>, _) ->
    try length(workerd_rpc_d1:db_list()) of
        N -> #{<<"resource_count">> => N}
    catch _:_ -> #{}
    end;
fetch_binding_stats(<<"analytics_engine">>, _) ->
    try length(workerd_rpc_analytics:datasets()) of
        N -> #{<<"resource_count">> => N}
    catch _:_ -> #{}
    end;
fetch_binding_stats(<<"hyperdrive">>, _) ->
    try length(workerd_rpc_hyperdrive:list()) of
        N -> #{<<"resource_count">> => N}
    catch _:_ -> #{}
    end;
fetch_binding_stats(_, _) ->
    #{}.

normalize_stats_map(Map) ->
    maps:fold(
        fun(K, V, Acc) -> Acc#{workerd_rpc_config:to_binary(K) => V} end,
        #{},
        Map
    ).

%%%===================================================================
%%% Fault-Isolated Plugin Execution
%%%===================================================================

execute_plugin_rpc(Mod, Op, Payload, Meta, TimeoutMs) ->
    Caller = self(),
    Ref = make_ref(),
    {Pid, MonRef} = spawn_monitor(fun() ->
        Res = try
            Mod:handle_rpc(Op, Payload, Meta)
        catch
            Class:Reason ->
                Msg = iolist_to_binary(io_lib:format("Native binding ~p crashed: ~p:~p", [Mod, Class, Reason])),
                {error, <<"plugin_error">>, Msg}
        end,
        Caller ! {Ref, Res}
    end),
    receive
        {Ref, Result} ->
            erlang:demonitor(MonRef, [flush]),
            Result;
        {'DOWN', MonRef, process, Pid, Reason} ->
            Msg = iolist_to_binary(io_lib:format("Native binding ~p exited: ~p", [Mod, Reason])),
            {error, <<"plugin_crash">>, Msg}
    after TimeoutMs ->
        erlang:demonitor(MonRef, [flush]),
        exit(Pid, kill),
        flush_ref(Ref),
        Msg = iolist_to_binary(io_lib:format("Native binding ~p timed out after ~pms", [Mod, TimeoutMs])),
        {error, <<"plugin_timeout">>, Msg}
    end.

execute_plugin_http(Mod, Method, SubPath, Headers, Body, Meta, TimeoutMs) ->
    Caller = self(),
    Ref = make_ref(),
    {Pid, MonRef} = spawn_monitor(fun() ->
        Res = try
            Mod:handle_http(Method, SubPath, Headers, Body, Meta)
        catch
            Class:Reason ->
                Msg = iolist_to_binary(io_lib:format("Native binding ~p HTTP crashed: ~p:~p", [Mod, Class, Reason])),
                http_error_reply(500, <<"plugin_error">>, Msg)
        end,
        Caller ! {Ref, Res}
    end),
    receive
        {Ref, {reply, Status, RespHdrs, RespBody}} ->
            erlang:demonitor(MonRef, [flush]),
            {reply, Status, RespHdrs, RespBody};
        {Ref, Other} ->
            erlang:demonitor(MonRef, [flush]),
            http_error_reply(500, <<"invalid_plugin_reply">>, workerd_rpc_config:to_binary(Other));
        {'DOWN', MonRef, process, Pid, Reason} ->
            Msg = iolist_to_binary(io_lib:format("Native binding ~p exited: ~p", [Mod, Reason])),
            http_error_reply(500, <<"plugin_crash">>, Msg)
    after TimeoutMs ->
        erlang:demonitor(MonRef, [flush]),
        exit(Pid, kill),
        flush_ref(Ref),
        Msg = iolist_to_binary(io_lib:format("Native binding ~p HTTP timed out after ~pms", [Mod, TimeoutMs])),
        http_error_reply(504, <<"plugin_timeout">>, Msg)
    end.

flush_ref(Ref) ->
    receive
        {Ref, _} -> ok
    after 0 ->
        ok
    end.

%%%===================================================================
%%% Built-In Core Binding Adapter (12 Phase 4/5 Bindings)
%%%===================================================================

dispatch_core_binding(<<"analytics_engine">>, <<"write">>, Payload, _Meta) ->
    Ds = maps:get(<<"dataset">>, Payload, <<"default">>),
    workerd_rpc_analytics:write_data_point(Ds, Payload);
dispatch_core_binding(<<"analytics_engine">>, <<"query">>, Payload, _Meta) ->
    Ds = maps:get(<<"dataset">>, Payload, <<"default">>),
    workerd_rpc_analytics:query(Ds, Payload);
dispatch_core_binding(<<"analytics_engine">>, <<"datasets">>, _Payload, _Meta) ->
    {ok, #{<<"datasets">> => workerd_rpc_analytics:datasets()}};

dispatch_core_binding(<<"rate_limiting">>, <<"check">>, Payload, _Meta) ->
    Ns = maps:get(<<"namespace">>, Payload, <<"default">>),
    Key = maps:get(<<"key">>, Payload, <<"default">>),
    Limit = maps:get(<<"limit">>, Payload, 60),
    Period = maps:get(<<"period">>, Payload, 60),
    workerd_rpc_ratelimit:check(Ns, Key, Limit, Period);

dispatch_core_binding(<<"hyperdrive">>, <<"list">>, _Payload, _Meta) ->
    {ok, #{<<"hyperdrives">> => workerd_rpc_hyperdrive:list()}};
dispatch_core_binding(<<"hyperdrive">>, <<"get">>, Payload, _Meta) ->
    Id = maps:get(<<"id">>, Payload, <<"default">>),
    case workerd_rpc_hyperdrive:get(Id) of
        {ok, Cfg} -> {ok, #{<<"found">> => true, <<"hyperdrive">> => Cfg}};
        {error, not_found} -> {ok, #{<<"found">> => false, <<"hyperdrive">> => null}}
    end;
dispatch_core_binding(<<"hyperdrive">>, <<"upsert">>, Payload, _Meta) ->
    Id = maps:get(<<"id">>, Payload, <<"default">>),
    workerd_rpc_hyperdrive:upsert(Id, Payload);

dispatch_core_binding(<<"kv">>, <<"get">>, Payload, _Meta) ->
    Ns = maps:get(<<"namespace">>, Payload, <<"default">>),
    Key = maps:get(<<"key">>, Payload, <<>>),
    case workerd_rpc_registry:kv_get(Ns, Key) of
        {ok, Val} -> {ok, #{<<"found">> => true, <<"value">> => Val}};
        {error, not_found} -> {ok, #{<<"found">> => false, <<"value">> => null}}
    end;
dispatch_core_binding(<<"kv">>, <<"put">>, Payload, _Meta) ->
    Ns = maps:get(<<"namespace">>, Payload, <<"default">>),
    Key = maps:get(<<"key">>, Payload, <<>>),
    Val = maps:get(<<"value">>, Payload, <<>>),
    ok = workerd_rpc_registry:kv_put(Ns, Key, Val, Payload),
    {ok, #{<<"ok">> => true}};
dispatch_core_binding(<<"kv">>, <<"delete">>, Payload, _Meta) ->
    Ns = maps:get(<<"namespace">>, Payload, <<"default">>),
    Key = maps:get(<<"key">>, Payload, <<>>),
    ok = workerd_rpc_registry:kv_delete(Ns, Key),
    {ok, #{<<"deleted">> => true}};
dispatch_core_binding(<<"kv">>, <<"list">>, Payload, _Meta) ->
    Ns = maps:get(<<"namespace">>, Payload, <<"default">>),
    #{keys := Keys, list_complete := Complete} = workerd_rpc_registry:kv_list(Ns, Payload),
    {ok, #{<<"keys">> => [#{<<"name">> => K} || K <- Keys], <<"list_complete">> => Complete}};

dispatch_core_binding(<<"r2">>, <<"list_buckets">>, _Payload, _Meta) ->
    {ok, #{<<"buckets">> => workerd_rpc_r2:bucket_list()}};
dispatch_core_binding(<<"d1">>, <<"list">>, _Payload, _Meta) ->
    {ok, #{<<"databases">> => workerd_rpc_d1:db_list()}};
dispatch_core_binding(<<"d1">>, <<"query">>, Payload, _Meta) ->
    Db = maps:get(<<"database">>, Payload, <<"default">>),
    Sql = maps:get(<<"sql">>, Payload, <<>>),
    Params = case maps:get(<<"params">>, Payload, []) of L when is_list(L) -> L; _ -> [] end,
    workerd_rpc_d1:query(Db, Sql, Params);
dispatch_core_binding(<<"queues">>, <<"stats">>, Payload, _Meta) ->
    Q = maps:get(<<"queue">>, Payload, <<"default">>),
    {ok, workerd_rpc_queue:stats(Q)};
dispatch_core_binding(<<"queues">>, <<"send">>, Payload, _Meta) ->
    Q = maps:get(<<"queue">>, Payload, <<"default">>),
    Msg = maps:get(<<"message">>, Payload, maps:get(<<"body">>, Payload, #{})),
    {ok, N} = workerd_rpc_queue:enqueue(Q, Msg),
    {ok, #{<<"ok">> => true, <<"accepted">> => N}};

dispatch_core_binding(Key, <<"info">>, _Payload, _Meta) ->
    case get_binding(Key) of
        {ok, Info} -> {ok, Info};
        _ -> {error, <<"binding_not_found">>, <<"Unknown binding">>}
    end;
dispatch_core_binding(Key, Op, _Payload, _Meta) ->
    {error, <<"unsupported_op">>,
     <<"Core binding '", Key/binary, "' does not support native_call op '", Op/binary, "'">>}.

%%%===================================================================
%%% Official 26 Cloudflare Workers Bindings Inventory (BINDINGS_MATRIX.md)
%%%===================================================================

official_bindings_seed() ->
    [
        %% 1. AI
        seed_entry(<<"ai">>, <<"AI">>, <<"AI & ML">>,
            <<"Run machine learning models (LLMs, embeddings, classification) on Workers AI or OpenAI-compatible upstreams">>,
            [<<"ai">>], <<"[ai]">>,
            <<"https://developers.cloudflare.com/workers-ai/get-started/workers-wrangler/">>,
            [<<"run">>, <<"models">>, <<"gateway_log">>], false, <<"unimplemented">>),

        %% 2. AI Search
        seed_entry(<<"ai_search">>, <<"AI Search">>, <<"AI & ML">>,
            <<"Managed RAG search and chat completions over indexed documents">>,
            [<<"ai_search">>, <<"ai_search_namespace">>], <<"[[ai_search]]">>,
            <<"https://developers.cloudflare.com/ai-search/api/search/workers-binding/">>,
            [<<"search">>, <<"chat_completions">>, <<"index_document">>, <<"delete_document">>, <<"list_instances">>], false, <<"unimplemented">>),

        %% 3. Analytics Engine (Phase 4/5 Core)
        seed_entry(<<"analytics_engine">>, <<"Analytics Engine">>, <<"Observability">>,
            <<"High-cardinality time-series analytics data point ingestion and querying">>,
            [<<"analytics_engine">>], <<"[[analytics_engine_datasets]]">>,
            <<"https://developers.cloudflare.com/analytics/analytics-engine/">>,
            [<<"write">>, <<"query">>, <<"datasets">>], true, <<"ets">>),

        %% 4. Analytics SQL binding
        seed_entry(<<"analytics_sql">>, <<"Analytics SQL binding">>, <<"Observability">>,
            <<"Parameterized SQL queries over Analytics Engine datasets and platform telemetry">>,
            [<<"analytics_sql">>, <<"analytics">>], <<"[analytics]">>,
            <<"https://developers.cloudflare.com/workers/runtime-apis/bindings/analytics-sql/">>,
            [<<"query">>, <<"datasets">>], false, <<"unimplemented">>),

        %% 5. Assets (Phase 4/5 Core)
        seed_entry(<<"assets">>, <<"Assets">>, <<"Compute & Assets">>,
            <<"Serve static frontend assets alongside Worker compute">>,
            [<<"assets">>], <<"[assets]">>,
            <<"https://developers.cloudflare.com/workers/static-assets/binding/">>,
            [<<"fetch">>, <<"list">>], true, <<"ets">>),

        %% 6. Browser Run
        seed_entry(<<"browser_run">>, <<"Browser Run">>, <<"Compute & Browser">>,
            <<"Headless browser quick actions (screenshot, PDF, content, markdown, links, scrape) and CDP fetch">>,
            [<<"browser">>], <<"[browser]">>,
            <<"https://developers.cloudflare.com/browser-run/">>,
            [<<"quick_action">>, <<"fetch">>, <<"sessions">>, <<"limits">>], false, <<"unimplemented">>),

        %% 7. D1 (Phase 4/5 Core)
        seed_entry(<<"d1">>, <<"D1">>, <<"Storage & Data">>,
            <<"Serverless SQLite-compatible relational database with prepared statements and batches">>,
            [<<"d1">>], <<"[[d1_databases]]">>,
            <<"https://developers.cloudflare.com/d1/">>,
            [<<"query">>, <<"batch">>, <<"exec">>, <<"list">>], true, <<"sqlite">>),

        %% 8. Dispatcher (Workers for Platforms)
        seed_entry(<<"dispatcher">>, <<"Dispatcher (Workers for Platforms)">>, <<"Compute & Routing">>,
            <<"Dynamic dispatch namespace routing to multi-tenant user Workers">>,
            [<<"dispatch_namespace">>], <<"[[dispatch_namespaces]]">>,
            <<"https://developers.cloudflare.com/cloudflare-for-platforms/workers-for-platforms/configuration/dynamic-dispatch/">>,
            [<<"dispatch">>, <<"register_script">>, <<"unregister_script">>, <<"list_scripts">>, <<"list_namespaces">>], false, <<"unimplemented">>),

        %% 9. Durable Objects (Phase 4/5 Core)
        seed_entry(<<"durable_objects">>, <<"Durable Objects">>, <<"Compute & State">>,
            <<"Strongly consistent stateful objects with transactional storage, locks, and alarms">>,
            [<<"durable_object_namespace">>], <<"[[durable_objects.bindings]]">>,
            <<"https://developers.cloudflare.com/durable-objects/">>,
            [<<"storage_get">>, <<"storage_put">>, <<"storage_delete">>, <<"storage_list">>, <<"alarm">>, <<"lock">>, <<"fetch">>], true, <<"ets">>),

        %% 10. Dynamic Worker Loaders
        seed_entry(<<"worker_loader">>, <<"Dynamic Worker Loaders">>, <<"Compute & Sandboxing">>,
            <<"Dynamically load and execute isolated Worker bundles at runtime">>,
            [<<"worker_loader">>], <<"[[worker_loaders]]">>,
            <<"https://developers.cloudflare.com/dynamic-workers/">>,
            [<<"load">>, <<"get">>, <<"invoke">>, <<"evict">>, <<"list">>], false, <<"unimplemented">>),

        %% 11. Environment Variables (Phase 4/5 Core)
        seed_entry(<<"vars">>, <<"Environment Variables">>, <<"Configuration">>,
            <<"Plain text and JSON environment variables injected into the Worker isolate">>,
            [<<"plain_text">>, <<"json">>], <<"[vars]">>,
            <<"https://developers.cloudflare.com/workers/configuration/environment-variables/">>,
            [<<"info">>], true, <<"in_isolate">>),

        %% 12. Hyperdrive (Phase 4/5 Core)
        seed_entry(<<"hyperdrive">>, <<"Hyperdrive">>, <<"Networking & DB">>,
            <<"Database connection pooling and parsed PostgreSQL/MySQL connection strings">>,
            [<<"hyperdrive">>], <<"[[hyperdrive]]">>,
            <<"https://developers.cloudflare.com/hyperdrive/">>,
            [<<"get">>, <<"upsert">>, <<"list">>], true, <<"ets">>),

        %% 13. Images
        seed_entry(<<"images">>, <<"Images">>, <<"Media">>,
            <<"Inspect image dimensions/format and run fluent resize, draw, and format conversion pipelines">>,
            [<<"images">>], <<"[images]">>,
            <<"https://developers.cloudflare.com/images/optimization/binding/">>,
            [<<"info">>, <<"transform">>], false, <<"unimplemented">>),

        %% 14. KV (Phase 4/5 Core)
        seed_entry(<<"kv">>, <<"KV">>, <<"Storage & Data">>,
            <<"Eventually-consistent globally replicated key-value store (HLC + LWW CRDT + tombstones)">>,
            [<<"kv_namespace">>], <<"[[kv_namespaces]]">>,
            <<"https://developers.cloudflare.com/kv/">>,
            [<<"get">>, <<"put">>, <<"delete">>, <<"list">>], true, <<"ets">>),

        %% 15. Media Transformations
        seed_entry(<<"media">>, <<"Media Transformations">>, <<"Media">>,
            <<"Transform video/audio streams into resized clips, frames, audio tracks, or spritesheets">>,
            [<<"media">>], <<"[media]">>,
            <<"https://developers.cloudflare.com/stream/transform-videos/bindings/">>,
            [<<"transform">>, <<"probe">>], false, <<"unimplemented">>),

        %% 16. mTLS
        seed_entry(<<"mtls">>, <<"mTLS">>, <<"Security & Networking">>,
            <<"Outbound mutual-TLS fetch presenting client X.509 certificates">>,
            [<<"mtls_certificate">>], <<"[[mtls_certificates]]">>,
            <<"https://developers.cloudflare.com/workers/runtime-apis/bindings/mtls/">>,
            [<<"fetch">>, <<"upsert_cert">>, <<"list_certs">>, <<"get_cert">>, <<"delete_cert">>], false, <<"unimplemented">>),

        %% 17. Queues (Phase 4/5 Core)
        seed_entry(<<"queues">>, <<"Queues">>, <<"Messaging">>,
            <<"Asynchronous message queues with producer batching, consumer delivery, retries, and DLQ">>,
            [<<"queue">>], <<"[[queues.producers]]">>,
            <<"https://developers.cloudflare.com/queues/">>,
            [<<"send">>, <<"send_batch">>, <<"stats">>], true, <<"ets">>),

        %% 18. R2 (Phase 4/5 Core)
        seed_entry(<<"r2">>, <<"R2">>, <<"Storage & Data">>,
            <<"S3-compatible object storage supporting S3/MinIO, filesystem PVC, and memory backends">>,
            [<<"r2_bucket">>], <<"[[r2_buckets]]">>,
            <<"https://developers.cloudflare.com/r2/">>,
            [<<"list_buckets">>, <<"get">>, <<"head">>, <<"put">>, <<"delete">>, <<"list">>], true, <<"memory">>),

        %% 19. Rate Limiting (Phase 4/5 Core)
        seed_entry(<<"rate_limiting">>, <<"Rate Limiting">>, <<"Security & Networking">>,
            <<"Low-latency sliding-window per-key rate limiting">>,
            [<<"ratelimit">>], <<"[[ratelimits]]">>,
            <<"https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/">>,
            [<<"check">>], true, <<"ets">>),

        %% 20. Secrets (Phase 4/5 Core)
        seed_entry(<<"secrets">>, <<"Secrets">>, <<"Security & Config">>,
            <<"Encrypted per-worker secrets backed by Kubernetes Secrets">>,
            [<<"secret_text">>, <<"secret_key">>], <<"wrangler secret put">>,
            <<"https://developers.cloudflare.com/workers/configuration/secrets/">>,
            [<<"info">>], true, <<"k8s_secret">>),

        %% 21. Secrets Store
        seed_entry(<<"secrets_store">>, <<"Secrets Store">>, <<"Security & Config">>,
            <<"Account-scoped runtime secrets store with AES-256-GCM encryption and rotation">>,
            [<<"secrets_store_secret">>], <<"[[secrets_store_secrets]]">>,
            <<"https://developers.cloudflare.com/secrets-store/integrations/workers/">>,
            [<<"get">>, <<"put">>, <<"delete">>, <<"list_stores">>, <<"list_secrets">>], false, <<"unimplemented">>),

        %% 22. Service bindings (Phase 4/5 Core)
        seed_entry(<<"services">>, <<"Service bindings">>, <<"Compute & Routing">>,
            <<"Zero-overhead Worker-to-Worker HTTP and RPC service bindings">>,
            [<<"service">>], <<"[[services]]">>,
            <<"https://developers.cloudflare.com/workers/runtime-apis/bindings/service-bindings/">>,
            [<<"info">>], true, <<"k8s_service">>),

        %% 23. Stream
        seed_entry(<<"stream">>, <<"Stream">>, <<"Media">>,
            <<"Video library management, direct uploads, signed playback JWTs, and watermarks">>,
            [<<"stream">>], <<"[stream]">>,
            <<"https://developers.cloudflare.com/stream/manage-video-library/bindings/">>,
            [<<"upload">>, <<"create_direct_upload">>, <<"list">>, <<"video_get">>, <<"video_update">>, <<"video_delete">>, <<"video_sign">>, <<"watermarks_list">>, <<"watermarks_create">>, <<"watermarks_delete">>], false, <<"unimplemented">>),

        %% 24. Vectorize
        seed_entry(<<"vectorize">>, <<"Vectorize">>, <<"AI & Data">>,
            <<"Vector database for semantic search supporting cosine, euclidean, dot-product, and metadata filters">>,
            [<<"vectorize">>], <<"[[vectorize]]">>,
            <<"https://developers.cloudflare.com/vectorize/reference/client-api/">>,
            [<<"create_index">>, <<"delete_index">>, <<"list_indexes">>, <<"describe">>, <<"insert">>, <<"upsert">>, <<"query">>, <<"query_by_id">>, <<"get_by_ids">>, <<"delete_by_ids">>, <<"create_metadata_index">>, <<"list_metadata_indexes">>, <<"delete_metadata_index">>], false, <<"unimplemented">>),

        %% 25. Version metadata
        seed_entry(<<"version_metadata">>, <<"Version metadata">>, <<"Observability">>,
            <<"Synchronous deployment version ID, tag, and UTC timestamp metadata">>,
            [<<"version_metadata">>], <<"[version_metadata]">>,
            <<"https://developers.cloudflare.com/workers/runtime-apis/bindings/version-metadata/">>,
            [<<"inspect">>], false, <<"unimplemented">>),

        %% 26. Workflows
        seed_entry(<<"workflows">>, <<"Workflows">>, <<"Orchestration">>,
            <<"Durable multi-step execution state machines with memoized steps, sleeps, and events">>,
            [<<"workflow">>], <<"[[workflows]]">>,
            <<"https://developers.cloudflare.com/workflows/build/workers-api/">>,
            [<<"create">>, <<"create_batch">>, <<"get">>, <<"status">>, <<"pause">>, <<"resume">>, <<"terminate">>, <<"restart">>, <<"send_event">>, <<"step_get">>, <<"step_put">>, <<"list_instances">>, <<"list_workflows">>], false, <<"unimplemented">>)
    ].

seed_entry(Key, Name, Category, Description, WranglerTypes, TomlBlock, DocsUrl, Methods, CoreImplemented, Backend) ->
    #{
        <<"key">> => Key,
        <<"name">> => Name,
        <<"category">> => Category,
        <<"description">> => Description,
        <<"wrangler_types">> => WranglerTypes,
        <<"toml_block">> => TomlBlock,
        <<"docs_url">> => DocsUrl,
        <<"default_enabled">> => true,
        <<"methods">> => Methods,
        <<"implemented">> => CoreImplemented,
        <<"builtin_core">> => CoreImplemented,
        <<"backend">> => Backend,
        <<"module">> => undefined
    }.

%%%===================================================================
%%% Internal Helpers
%%%===================================================================

lookup_entry(KeyOrType) ->
    KeyBin = norm_key(KeyOrType),
    case ets:whereis(?PLUGINS_TAB) of
        undefined ->
            find_in_list(KeyBin, official_bindings_seed());
        _ ->
            case ets:lookup(?PLUGINS_TAB, KeyBin) of
                [{_, Entry}] ->
                    {ok, Entry};
                [] ->
                    All = [E || {_K, E} <- ets:tab2list(?PLUGINS_TAB)],
                    find_by_wrangler_type(KeyBin, All)
            end
    end.

find_in_list(KeyBin, List) ->
    case lists:search(fun(E) -> maps:get(<<"key">>, E) =:= KeyBin end, List) of
        {value, E} -> {ok, E};
        false -> find_by_wrangler_type(KeyBin, List)
    end.

find_by_wrangler_type(TypeBin, List) ->
    case lists:search(
        fun(E) ->
            lists:member(TypeBin, maps:get(<<"wrangler_types">>, E, []))
        end,
        List
    ) of
        {value, E} -> {ok, E};
        false -> not_found
    end.

timeout_for_binding(Key) ->
    Cfg = workerd_rpc_config:binding_config(Key),
    max(100, workerd_rpc_config:to_integer(maps:get(<<"timeout_ms">>, Cfg, ?DEFAULT_TIMEOUT_MS), ?DEFAULT_TIMEOUT_MS)).

disabled_error(Key) ->
    {error, <<"binding_disabled">>,
     <<"Binding '", Key/binary, "' is disabled by cluster configuration (bindings.", Key/binary, ".enabled=false)">>}.

disabled_http_reply(Key) ->
    {error, Code, Msg} = disabled_error(Key),
    http_error_reply(403, Code, Msg).

http_error_reply(Status, Code, Msg) ->
    Body = workerd_rpc_config:json_encode(#{
        <<"ok">> => false,
        <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}
    }),
    {reply, Status, [{<<"Content-Type">>, <<"application/json">>}], Body}.

rpc_result_to_http({ok, Result}) ->
    Body = workerd_rpc_config:json_encode(#{<<"ok">> => true, <<"result">> => Result}),
    {reply, 200, [{<<"Content-Type">>, <<"application/json">>}], Body};
rpc_result_to_http({error, <<"binding_disabled">> = Code, Msg}) ->
    http_error_reply(403, Code, Msg);
rpc_result_to_http({error, <<"downstream_not_configured">> = Code, Msg}) ->
    http_error_reply(412, Code, Msg);
rpc_result_to_http({error, <<"binding_not_found">> = Code, Msg}) ->
    http_error_reply(404, Code, Msg);
rpc_result_to_http({error, <<"not_found">> = Code, Msg}) ->
    http_error_reply(404, Code, Msg);
rpc_result_to_http({error, <<"binding_not_implemented">> = Code, Msg}) ->
    http_error_reply(501, Code, Msg);
rpc_result_to_http({error, Code, Msg}) ->
    http_error_reply(400, workerd_rpc_config:to_binary(Code), workerd_rpc_config:to_binary(Msg)).

decode_json_object_strict(<<>>) ->
    {ok, #{}};
decode_json_object_strict(Body) ->
    case workerd_rpc_config:json_decode(Body) of
        {ok, Map} when is_map(Map) -> {ok, Map};
        _ -> error
    end.

decode_json_object_if_json(Headers, <<>>) ->
    case maps:get(<<"content-type">>, Headers, <<>>) of
        <<>> -> {ok, #{}};
        CT ->
            case binary:match(string:lowercase(CT), <<"json">>) =/= nomatch of
                true -> {ok, #{}};
                false -> not_json
            end
    end;
decode_json_object_if_json(Headers, Body) ->
    CT = string:lowercase(maps:get(<<"content-type">>, Headers, <<"application/json">>)),
    case binary:match(CT, <<"json">>) =/= nomatch of
        true ->
            case workerd_rpc_config:json_decode(Body) of
                {ok, Map} when is_map(Map) -> {ok, Map};
                _ -> not_json
            end;
        false ->
            not_json
    end.

pick_bin(Map, Keys, Default) ->
    case pick_val(Map, Keys, undefined) of
        undefined -> Default;
        Val -> workerd_rpc_config:to_binary(Val)
    end.

pick_val(_Map, [], Default) ->
    Default;
pick_val(Map, [K | Rest], Default) ->
    case maps:find(K, Map) of
        {ok, V} when V =/= undefined -> V;
        _ -> pick_val(Map, Rest, Default)
    end.

norm_key(K) ->
    string:lowercase(string:trim(workerd_rpc_config:to_binary(K))).

norm_filter(undefined) -> <<>>;
norm_filter(null) -> <<>>;
norm_filter(<<>>) -> <<>>;
norm_filter("") -> <<>>;
norm_filter(V) -> string:trim(workerd_rpc_config:to_binary(V)).
