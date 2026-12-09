-module(workerd_binding_version_metadata).
-behaviour(workerd_native_binding).

%% Native Cloudflare Workers Version Metadata binding plugin
%% (docs/BINDINGS_MATRIX.md §2.13, [version_metadata], type: version_metadata).
%%
%% At runtime inside workerd, capnpgen injects an in-isolate JSON binding
%% (env.CF_VERSION_METADATA -> { id, tag, timestamp }) with zero network hops.
%% This Erlang plugin registers catalog metadata, tracks deployed worker
%% version metadata in ETS (with automatic fallback to workerd_rpc_registry
%% routes), and serves inspect/get/upsert/list/delete RPC & HTTP lookups.

-export([
    info/0,
    init/1,
    handle_rpc/3,
    handle_http/5,
    stats/0
]).

-define(META_TAB, workerd_binding_version_metadata_tab).

%%%===================================================================
%%% workerd_native_binding callbacks
%%%===================================================================

info() ->
    #{
        key => <<"version_metadata">>,
        name => <<"Version metadata">>,
        wrangler_types => [<<"version_metadata">>],
        category => <<"Observability">>,
        description => <<"Synchronous deployment version ID, tag, and UTC timestamp metadata">>,
        toml_block => <<"[version_metadata]">>,
        docs_url => <<"https://developers.cloudflare.com/workers/runtime-apis/bindings/version-metadata/">>,
        default_enabled => true,
        methods => [<<"inspect">>, <<"upsert">>, <<"get">>, <<"list">>, <<"delete">>],
        backend => <<"in_isolate">>,
        requires_downstream => false,
        downstream_configured => true,
        downstream_provider => <<"native_in_isolate">>,
        downstream_hint => <<>>
    }.

init(_Config) ->
    ensure_table(),
    ok.

stats() ->
    Versions = merged_versions(<<>>),
    Count = length(Versions),
    #{
        <<"resource_count">> => Count,
        <<"worker_count">> => Count,
        <<"requires_downstream">> => false,
        <<"downstream_configured">> => true,
        <<"downstream_provider">> => <<"native_in_isolate">>,
        <<"downstream_hint">> => <<>>
    }.

%%%===================================================================
%%% RPC Dispatch
%%%===================================================================

handle_rpc(<<"inspect">>, Payload, _Meta) ->
    ensure_table(),
    Worker = pick_worker(Payload),
    case Worker of
        <<>> ->
            case pick_version_id(Payload) of
                <<>> ->
                    NsFilter = pick_namespace_opt(Payload),
                    Versions = merged_versions(NsFilter),
                    {ok, #{
                        <<"binding">> => <<"version_metadata">>,
                        <<"mode">> => <<"in_isolate">>,
                        <<"requires_downstream">> => false,
                        <<"downstream_configured">> => true,
                        <<"workers">> => Versions,
                        <<"count">> => length(Versions)
                    }};
                InlineId ->
                    Tag = pick_tag(Payload),
                    Timestamp = pick_timestamp_or_now(Payload),
                    {ok, #{
                        <<"id">> => InlineId,
                        <<"tag">> => Tag,
                        <<"timestamp">> => Timestamp,
                        <<"source">> => <<"payload">>
                    }}
            end;
        _ ->
            NsOpt = pick_namespace_opt(Payload),
            lookup_worker_metadata(NsOpt, Worker)
    end;

handle_rpc(<<"get">>, Payload, _Meta) ->
    ensure_table(),
    case pick_worker(Payload) of
        <<>> ->
            {error, <<"invalid_params">>, <<"worker is required">>};
        Worker ->
            NsOpt = pick_namespace_opt(Payload),
            lookup_worker_metadata(NsOpt, Worker)
    end;

handle_rpc(<<"upsert">>, Payload, _Meta) ->
    ensure_table(),
    case pick_worker(Payload) of
        <<>> ->
            {error, <<"invalid_params">>, <<"worker is required">>};
        Worker ->
            Ns = pick_namespace_default(Payload),
            Id = pick_version_id(Payload),
            Tag = pick_tag(Payload),
            Timestamp = pick_timestamp_or_now(Payload),
            Entry = #{
                <<"worker">> => Worker,
                <<"namespace">> => Ns,
                <<"id">> => Id,
                <<"tag">> => Tag,
                <<"timestamp">> => Timestamp
            },
            ets:insert(?META_TAB, {{Ns, Worker}, Entry}),
            {ok, Entry#{<<"source">> => <<"metadata_store">>}}
    end;

handle_rpc(<<"list">>, Payload, _Meta) ->
    ensure_table(),
    NsFilter = pick_namespace_opt(Payload),
    Versions = merged_versions(NsFilter),
    {ok, #{
        <<"versions">> => Versions,
        <<"count">> => length(Versions)
    }};

handle_rpc(<<"delete">>, Payload, _Meta) ->
    ensure_table(),
    case pick_worker(Payload) of
        <<>> ->
            {error, <<"invalid_params">>, <<"worker is required">>};
        Worker ->
            Ns = pick_namespace_default(Payload),
            Key = {Ns, Worker},
            Existed = ets:member(?META_TAB, Key),
            ets:delete(?META_TAB, Key),
            {ok, #{
                <<"deleted">> => Existed,
                <<"worker">> => Worker,
                <<"namespace">> => Ns
            }}
    end;

handle_rpc(Op, _Payload, _Meta) ->
    OpBin = workerd_rpc_config:to_binary(Op),
    {error, <<"unsupported_op">>, <<"Unsupported version_metadata operation: ", OpBin/binary>>}.

%%%===================================================================
%%% HTTP Dispatch (GET convenience endpoints + JSON validation)
%%%===================================================================

handle_http(<<"GET">>, [<<"inspect">>], _Headers, _Body, Meta) ->
    rpc_reply(handle_rpc(<<"inspect">>, #{}, Meta));
handle_http(<<"GET">>, [<<"inspect">>, Worker], _Headers, _Body, Meta) ->
    rpc_reply(handle_rpc(<<"inspect">>, #{<<"worker">> => Worker}, Meta));
handle_http(<<"GET">>, [<<"inspect">>, Ns, Worker], _Headers, _Body, Meta) ->
    rpc_reply(handle_rpc(<<"inspect">>, #{<<"namespace">> => Ns, <<"worker">> => Worker}, Meta));
handle_http(<<"GET">>, [<<"list">>], _Headers, _Body, Meta) ->
    rpc_reply(handle_rpc(<<"list">>, #{}, Meta));
handle_http(<<"POST">>, [_Op], _Headers, _Body, _Meta) ->
    json_error(400, <<"invalid_json">>, <<"Expected JSON object payload">>);
handle_http(_Method, _SubPath, _Headers, _Body, _Meta) ->
    json_error(405, <<"method_not_allowed">>,
        <<"Use POST /rpc/v1/native/version_metadata/:op or GET /rpc/v1/native/version_metadata/inspect[/:worker]">>).

%%%===================================================================
%%% Internal Helpers
%%%===================================================================

ensure_table() ->
    case ets:whereis(?META_TAB) of
        undefined ->
            try
                ets:new(?META_TAB, [named_table, public, set, {read_concurrency, true}]),
                ok
            catch
                error:badarg -> ok
            end;
        _ ->
            ok
    end.

lookup_worker_metadata(NsOpt, Worker) ->
    Stored = lookup_stored(NsOpt, Worker),
    Route = lookup_route(NsOpt, Worker),
    case {Stored, Route} of
        {{ok, Entry}, {ok, RouteMap}} ->
            Enriched = enrich_from_route(Entry, RouteMap),
            {ok, Enriched#{<<"found">> => true, <<"source">> => <<"metadata_store">>}};
        {{ok, Entry}, not_found} ->
            {ok, Entry#{<<"found">> => true, <<"source">> => <<"metadata_store">>}};
        {not_found, {ok, RouteMap}} ->
            Entry = route_to_metadata(RouteMap),
            {ok, Entry#{<<"found">> => true, <<"source">> => <<"route_registry">>}};
        {not_found, not_found} ->
            {error, <<"not_found">>, <<"Version metadata not found for worker '", Worker/binary, "'">>}
    end.

lookup_stored(<<>>, Worker) ->
    case ets:lookup(?META_TAB, {<<"default">>, Worker}) of
        [{_, Entry}] ->
            {ok, Entry};
        [] ->
            Matches = [E || {{_Ns, W}, E} <- ets:tab2list(?META_TAB), W =:= Worker],
            case lists:sort(fun sort_entry/2, Matches) of
                [First | _] -> {ok, First};
                [] -> not_found
            end
    end;
lookup_stored(Ns, Worker) ->
    case ets:lookup(?META_TAB, {Ns, Worker}) of
        [{_, Entry}] -> {ok, Entry};
        [] -> not_found
    end.

lookup_route(NsOpt, Worker) ->
    NsArg = case NsOpt of
        <<>> -> undefined;
        Ns -> Ns
    end,
    try workerd_rpc_registry:route_resolve(NsArg, Worker) of
        {ok, Route} when is_map(Route) -> {ok, Route};
        _ -> not_found
    catch
        _:_ -> not_found
    end.

enrich_from_route(Entry, Route) ->
    Id = case maps:get(<<"id">>, Entry, <<>>) of
        <<>> -> workerd_rpc_config:to_binary(maps:get(<<"version_id">>, Route, <<>>));
        Existing -> Existing
    end,
    Entry#{<<"id">> => Id}.

route_to_metadata(Route) ->
    Worker = workerd_rpc_config:to_binary(maps:get(<<"worker">>, Route, <<>>)),
    Ns = workerd_rpc_config:to_binary(maps:get(<<"namespace">>, Route, <<"default">>)),
    VersionId = workerd_rpc_config:to_binary(maps:get(<<"version_id">>, Route, <<>>)),
    Tag = workerd_rpc_config:to_binary(maps:get(<<"tag">>, Route, <<>>)),
    Timestamp = case maps:get(<<"updated_at">>, Route, undefined) of
        Ms when is_integer(Ms), Ms > 0 ->
            workerd_rpc_config:iso8601_from_ms(Ms);
        TsBin when is_binary(TsBin), TsBin =/= <<>> ->
            TsBin;
        _ ->
            workerd_rpc_config:iso8601_now()
    end,
    #{
        <<"worker">> => Worker,
        <<"namespace">> => Ns,
        <<"id">> => VersionId,
        <<"tag">> => Tag,
        <<"timestamp">> => Timestamp
    }.

merged_versions(NsFilter) ->
    ensure_table(),
    RouteEntries = safe_route_list(NsFilter),
    BaseMap = lists:foldl(
        fun(Route, Acc) ->
            Meta = route_to_metadata(Route),
            Key = {maps:get(<<"namespace">>, Meta), maps:get(<<"worker">>, Meta)},
            Acc#{Key => Meta#{<<"source">> => <<"route_registry">>}}
        end,
        #{},
        RouteEntries
    ),
    StoredEntries = [
        {Key, Entry}
        || {Key = {Ns, _W}, Entry} <- ets:tab2list(?META_TAB),
           NsFilter =:= <<>> orelse Ns =:= NsFilter
    ],
    MergedMap = lists:foldl(
        fun({Key, Entry}, Acc) ->
            Enriched = case maps:find(Key, Acc) of
                {ok, RouteMeta} ->
                    case maps:get(<<"id">>, Entry, <<>>) of
                        <<>> -> Entry#{<<"id">> => maps:get(<<"id">>, RouteMeta, <<>>)};
                        _ -> Entry
                    end;
                error ->
                    Entry
            end,
            Acc#{Key => Enriched#{<<"source">> => <<"metadata_store">>}}
        end,
        BaseMap,
        StoredEntries
    ),
    lists:sort(fun sort_entry/2, maps:values(MergedMap)).

safe_route_list(NsFilter) ->
    try workerd_rpc_registry:route_list(NsFilter) of
        Routes when is_list(Routes) -> Routes;
        _ -> []
    catch
        _:_ -> []
    end.

sort_entry(A, B) ->
    {maps:get(<<"namespace">>, A, <<>>), maps:get(<<"worker">>, A, <<>>)} =<
        {maps:get(<<"namespace">>, B, <<>>), maps:get(<<"worker">>, B, <<>>)}.

pick_worker(Map) ->
    first_bin(Map, [<<"worker">>, <<"script_name">>, <<"scriptName">>, <<"name">>], <<>>).

pick_namespace_opt(Map) ->
    first_bin(Map, [<<"namespace">>, <<"ns">>], <<>>).

pick_namespace_default(Map) ->
    case pick_namespace_opt(Map) of
        <<>> -> <<"default">>;
        Ns -> Ns
    end.

pick_version_id(Map) ->
    first_bin(Map, [<<"id">>, <<"version_id">>, <<"versionId">>, <<"active_version_id">>, <<"activeVersionId">>], <<>>).

pick_tag(Map) ->
    first_bin(Map, [<<"tag">>, <<"version_tag">>, <<"versionTag">>], <<>>).

pick_timestamp_or_now(Map) ->
    case first_bin(Map, [<<"timestamp">>, <<"deployed_at">>, <<"deployedAt">>], <<>>) of
        <<>> -> workerd_rpc_config:iso8601_now();
        Ts -> Ts
    end.

first_bin(_Map, [], Default) ->
    Default;
first_bin(Map, [K | Rest], Default) ->
    case maps:find(K, Map) of
        {ok, V} when V =/= undefined, V =/= null ->
            Bin = string:trim(workerd_rpc_config:to_binary(V)),
            case Bin of
                <<>> -> first_bin(Map, Rest, Default);
                _ -> Bin
            end;
        _ ->
            first_bin(Map, Rest, Default)
    end.

rpc_reply({ok, Result}) ->
    Body = workerd_rpc_config:json_encode(#{<<"ok">> => true, <<"result">> => Result}),
    {reply, 200, [{<<"Content-Type">>, <<"application/json">>}], Body};
rpc_reply({error, <<"not_found">> = Code, Msg}) ->
    json_error(404, Code, Msg);
rpc_reply({error, Code, Msg}) ->
    json_error(400, workerd_rpc_config:to_binary(Code), workerd_rpc_config:to_binary(Msg)).

json_error(Status, Code, Msg) ->
    Body = workerd_rpc_config:json_encode(#{
        <<"ok">> => false,
        <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}
    }),
    {reply, Status, [{<<"Content-Type">>, <<"application/json">>}], Body}.
