-module(workerd_binding_secrets_store).
-behaviour(workerd_native_binding).

%% Cloudflare Workers Secrets Store binding plugin (docs/BINDINGS_MATRIX.md §2.10).
%%
%% Downstream-required connector fetching secret values live at runtime from:
%%   - HashiCorp Vault KV v2 API (`vault`: /v1/<mount>/data/<name>)
%%   - Kubernetes Secrets API (`k8s`: /api/v1/namespaces/<ns>/secrets/<name>)
%%   - Generic HTTP secret store (`http`: /secrets/<name>)
%%   - Azure Key Vault (`azure_key_vault`: /secrets/<name>?api-version=7.4)
%%
%% Includes a short-TTL public ETS cache (default 30s, configurable via
%% BINDING_SECRETS_STORE_CACHE_TTL_MS) with automatic invalidation on put/delete.

-export([
    info/0,
    init/1,
    handle_rpc/3,
    stats/0,
    clear_cache/0
]).

-define(CACHE_TAB, workerd_binding_secrets_store_cache).
-define(DEFAULT_MOUNT, <<"secret">>).
-define(DEFAULT_NAMESPACE, <<"default">>).
-define(DEFAULT_CACHE_TTL_MS, 30000).
-define(DEFAULT_TIMEOUT_MS, 10000).
-define(AZURE_API_VERSION, <<"7.4">>).

%%%===================================================================
%%% workerd_native_binding Callbacks
%%%===================================================================

info() ->
    Cfg = resolve_config(#{}),
    #{
        key => <<"secrets_store">>,
        name => <<"Secrets Store">>,
        wrangler_types => [<<"secrets_store_secret">>],
        category => <<"Security & Config">>,
        description => <<"Account-scoped runtime secrets store backed by HashiCorp Vault KV v2, Kubernetes Secrets API, Azure Key Vault, or generic HTTP secret store">>,
        toml_block => <<"[[secrets_store_secrets]]">>,
        docs_url => <<"https://developers.cloudflare.com/secrets-store/integrations/workers/">>,
        default_enabled => true,
        backend => <<"secrets_store_connector">>,
        requires_downstream => true,
        downstream_configured => is_configured(Cfg),
        downstream_provider => maps:get(provider, Cfg),
        downstream_hint => downstream_hint(),
        methods => [<<"get">>, <<"put">>, <<"delete">>, <<"list_stores">>, <<"list_secrets">>]
    }.

init(_Config) ->
    ensure_cache_table(),
    ok.

stats() ->
    Cfg = resolve_config(#{}),
    CachedCount = count_live_cache_entries(),
    #{
        <<"resource_count">> => CachedCount,
        <<"cached_secrets">> => CachedCount,
        <<"cache_ttl_ms">> => maps:get(cache_ttl_ms, Cfg),
        <<"requires_downstream">> => true,
        <<"downstream_configured">> => is_configured(Cfg),
        <<"downstream_provider">> => maps:get(provider, Cfg),
        <<"downstream_hint">> => downstream_hint()
    }.

clear_cache() ->
    case ets:whereis(?CACHE_TAB) of
        undefined -> ok;
        _ ->
            true = ets:delete_all_objects(?CACHE_TAB),
            ok
    end.

handle_rpc(<<"get">>, Payload, Meta) ->
    with_configured_downstream(Payload, Meta, fun(Cfg) ->
        do_get(Cfg, Payload)
    end);
handle_rpc(<<"put">>, Payload, Meta) ->
    with_configured_downstream(Payload, Meta, fun(Cfg) ->
        do_put(Cfg, Payload)
    end);
handle_rpc(<<"delete">>, Payload, Meta) ->
    with_configured_downstream(Payload, Meta, fun(Cfg) ->
        do_delete(Cfg, Payload)
    end);
handle_rpc(<<"list_stores">>, Payload, Meta) ->
    with_configured_downstream(Payload, Meta, fun(Cfg) ->
        do_list_stores(Cfg, Payload)
    end);
handle_rpc(<<"list_secrets">>, Payload, Meta) ->
    with_configured_downstream(Payload, Meta, fun(Cfg) ->
        do_list_secrets(Cfg, Payload)
    end);
handle_rpc(Op, _Payload, _Meta) ->
    {error, <<"unsupported_op">>,
     <<"Secrets Store binding does not support op '", (workerd_rpc_config:to_binary(Op))/binary, "'">>}.

%%%===================================================================
%%% Core Operations
%%%===================================================================

do_get(Cfg, Payload) ->
    SecretName = extract_secret_name(Payload),
    case SecretName of
        <<>> ->
            {error, <<"invalid_argument">>, <<"secret_name is required">>};
        _ ->
            StoreId = extract_store_id(Payload),
            FieldKey = extract_field_key(Payload),
            BypassCache = maps:get(<<"bypass_cache">>, Payload, false) =:= true,
            CacheTtlMs = maps:get(cache_ttl_ms, Cfg),
            CacheKey = cache_key(Cfg, StoreId, SecretName, FieldKey),
            case (not BypassCache) andalso CacheTtlMs > 0 andalso cache_lookup(CacheKey) of
                {hit, Value, ExtraMeta} ->
                    {ok, build_get_response(Cfg, StoreId, SecretName, Value, true, ExtraMeta)};
                _ ->
                    case fetch_from_provider(Cfg, StoreId, SecretName, FieldKey, Payload) of
                        {ok, Value, ExtraMeta} ->
                            case CacheTtlMs > 0 of
                                true -> cache_store(CacheKey, Value, ExtraMeta, CacheTtlMs);
                                false -> ok
                            end,
                            {ok, build_get_response(Cfg, StoreId, SecretName, Value, false, ExtraMeta)};
                        {error, Code, Msg} ->
                            {error, Code, Msg}
                    end
            end
    end.

do_put(Cfg, Payload) ->
    SecretName = extract_secret_name(Payload),
    HasValue = maps:is_key(<<"value">>, Payload),
    case {SecretName, HasValue} of
        {<<>>, _} ->
            {error, <<"invalid_argument">>, <<"secret_name is required">>};
        {_, false} ->
            {error, <<"invalid_argument">>, <<"value is required">>};
        {_, true} ->
            StoreId = extract_store_id(Payload),
            FieldKey = extract_field_key(Payload),
            Value = workerd_rpc_config:to_binary(maps:get(<<"value">>, Payload)),
            case put_to_provider(Cfg, StoreId, SecretName, FieldKey, Value, Payload) of
                {ok, ExtraMeta} ->
                    cache_invalidate(Cfg, StoreId, SecretName),
                    Base = #{
                        <<"ok">> => true,
                        <<"store_id">> => StoreId,
                        <<"secret_name">> => SecretName,
                        <<"provider">> => maps:get(provider, Cfg)
                    },
                    {ok, maps:merge(Base, ExtraMeta)};
                {error, Code, Msg} ->
                    {error, Code, Msg}
            end
    end.

do_delete(Cfg, Payload) ->
    SecretName = extract_secret_name(Payload),
    case SecretName of
        <<>> ->
            {error, <<"invalid_argument">>, <<"secret_name is required">>};
        _ ->
            StoreId = extract_store_id(Payload),
            case delete_from_provider(Cfg, StoreId, SecretName, Payload) of
                ok ->
                    cache_invalidate(Cfg, StoreId, SecretName),
                    {ok, #{
                        <<"deleted">> => true,
                        <<"store_id">> => StoreId,
                        <<"secret_name">> => SecretName,
                        <<"provider">> => maps:get(provider, Cfg)
                    }};
                {error, Code, Msg} ->
                    {error, Code, Msg}
            end
    end.

do_list_stores(Cfg, Payload) ->
    case list_stores_from_provider(Cfg, Payload) of
        {ok, Stores} ->
            {ok, #{
                <<"stores">> => Stores,
                <<"provider">> => maps:get(provider, Cfg)
            }};
        {error, Code, Msg} ->
            {error, Code, Msg}
    end.

do_list_secrets(Cfg, Payload) ->
    StoreId = extract_store_id(Payload),
    case list_secrets_from_provider(Cfg, StoreId, Payload) of
        {ok, Secrets} ->
            {ok, #{
                <<"secrets">> => Secrets,
                <<"store_id">> => StoreId,
                <<"provider">> => maps:get(provider, Cfg)
            }};
        {error, Code, Msg} ->
            {error, Code, Msg}
    end.

build_get_response(Cfg, StoreId, SecretName, Value, Cached, ExtraMeta) ->
    Base = #{
        <<"value">> => Value,
        <<"store_id">> => StoreId,
        <<"secret_name">> => SecretName,
        <<"provider">> => maps:get(provider, Cfg),
        <<"cached">> => Cached
    },
    maps:merge(Base, ExtraMeta).

%%%===================================================================
%%% Provider Dispatch: Vault KV v2 | Kubernetes Secrets | HTTP | Azure KV
%%%===================================================================

fetch_from_provider(#{provider := <<"vault">>} = Cfg, StoreId, SecretName, FieldKey, _Payload) ->
    vault_get(Cfg, StoreId, SecretName, FieldKey);
fetch_from_provider(#{provider := <<"k8s">>} = Cfg, StoreId, SecretName, FieldKey, _Payload) ->
    k8s_get(Cfg, StoreId, SecretName, FieldKey);
fetch_from_provider(#{provider := <<"http">>} = Cfg, StoreId, SecretName, FieldKey, _Payload) ->
    http_store_get(Cfg, StoreId, SecretName, FieldKey);
fetch_from_provider(#{provider := <<"azure_key_vault">>} = Cfg, StoreId, SecretName, _FieldKey, _Payload) ->
    azure_get(Cfg, StoreId, SecretName);
fetch_from_provider(#{provider := Other}, _StoreId, _SecretName, _FieldKey, _Payload) ->
    {error, <<"unsupported_provider">>,
     <<"Unsupported secrets_store provider '", Other/binary, "' (expected vault, k8s, http, or azure_key_vault)">>}.

put_to_provider(#{provider := <<"vault">>} = Cfg, StoreId, SecretName, FieldKey, Value, _Payload) ->
    vault_put(Cfg, StoreId, SecretName, FieldKey, Value);
put_to_provider(#{provider := <<"k8s">>} = Cfg, StoreId, SecretName, FieldKey, Value, _Payload) ->
    k8s_put(Cfg, StoreId, SecretName, FieldKey, Value);
put_to_provider(#{provider := <<"http">>} = Cfg, StoreId, SecretName, FieldKey, Value, _Payload) ->
    http_store_put(Cfg, StoreId, SecretName, FieldKey, Value);
put_to_provider(#{provider := <<"azure_key_vault">>} = Cfg, _StoreId, SecretName, _FieldKey, Value, _Payload) ->
    azure_put(Cfg, SecretName, Value);
put_to_provider(#{provider := Other}, _StoreId, _SecretName, _FieldKey, _Value, _Payload) ->
    {error, <<"unsupported_provider">>,
     <<"Unsupported secrets_store provider '", Other/binary, "'">>}.

delete_from_provider(#{provider := <<"vault">>} = Cfg, StoreId, SecretName, _Payload) ->
    vault_delete(Cfg, StoreId, SecretName);
delete_from_provider(#{provider := <<"k8s">>} = Cfg, StoreId, SecretName, _Payload) ->
    k8s_delete(Cfg, StoreId, SecretName);
delete_from_provider(#{provider := <<"http">>} = Cfg, StoreId, SecretName, _Payload) ->
    http_store_delete(Cfg, StoreId, SecretName);
delete_from_provider(#{provider := <<"azure_key_vault">>} = Cfg, _StoreId, SecretName, _Payload) ->
    azure_delete(Cfg, SecretName);
delete_from_provider(#{provider := Other}, _StoreId, _SecretName, _Payload) ->
    {error, <<"unsupported_provider">>,
     <<"Unsupported secrets_store provider '", Other/binary, "'">>}.

list_stores_from_provider(#{provider := <<"vault">>} = Cfg, _Payload) ->
    vault_list_stores(Cfg);
list_stores_from_provider(#{provider := <<"k8s">>} = Cfg, _Payload) ->
    k8s_list_stores(Cfg);
list_stores_from_provider(#{provider := <<"http">>} = Cfg, _Payload) ->
    http_store_list_stores(Cfg);
list_stores_from_provider(#{provider := <<"azure_key_vault">>} = Cfg, _Payload) ->
    {ok, [#{<<"id">> => maps:get(endpoint, Cfg), <<"name">> => maps:get(endpoint, Cfg), <<"provider">> => <<"azure_key_vault">>}]};
list_stores_from_provider(#{provider := Other}, _Payload) ->
    {error, <<"unsupported_provider">>,
     <<"Unsupported secrets_store provider '", Other/binary, "'">>}.

list_secrets_from_provider(#{provider := <<"vault">>} = Cfg, StoreId, _Payload) ->
    vault_list_secrets(Cfg, StoreId);
list_secrets_from_provider(#{provider := <<"k8s">>} = Cfg, StoreId, _Payload) ->
    k8s_list_secrets(Cfg, StoreId);
list_secrets_from_provider(#{provider := <<"http">>} = Cfg, StoreId, _Payload) ->
    http_store_list_secrets(Cfg, StoreId);
list_secrets_from_provider(#{provider := <<"azure_key_vault">>} = Cfg, _StoreId, _Payload) ->
    azure_list_secrets(Cfg);
list_secrets_from_provider(#{provider := Other}, _StoreId, _Payload) ->
    {error, <<"unsupported_provider">>,
     <<"Unsupported secrets_store provider '", Other/binary, "'">>}.

%%%===================================================================
%%% 1. HashiCorp Vault KV v2 Connector
%%%===================================================================

vault_get(Cfg, StoreId, SecretName, FieldKey) ->
    Paths = candidate_secret_paths(StoreId, SecretName),
    vault_get_try_paths(Cfg, Paths, SecretName, FieldKey).

vault_get_try_paths(Cfg, [Path | Rest], SecretName, FieldKey) ->
    Url = vault_kv2_url(Cfg, <<"data">>, Path),
    case http_json_request(get, Url, vault_headers(Cfg), <<>>, Cfg) of
        {ok, 200, Body} ->
            extract_vault_secret(Body, SecretName, FieldKey);
        {ok, 404, _} when Rest =/= [] ->
            vault_get_try_paths(Cfg, Rest, SecretName, FieldKey);
        {ok, 404, _} ->
            {error, <<"not_found">>, <<"Secret '", SecretName/binary, "' not found in Vault">>};
        Other ->
            map_http_error(<<"vault">>, Other)
    end.

vault_put(Cfg, StoreId, SecretName, FieldKey, Value) ->
    Path = primary_secret_path(StoreId, SecretName),
    Url = vault_kv2_url(Cfg, <<"data">>, Path),
    DataKey = case FieldKey of
        <<>> -> <<"value">>;
        K -> K
    end,
    ReqBody = workerd_rpc_config:json_encode(#{<<"data">> => #{DataKey => Value}}),
    case http_json_request(post, Url, vault_headers(Cfg), ReqBody, Cfg) of
        {ok, Status, Body} when Status =:= 200; Status =:= 201; Status =:= 204 ->
            Meta = case decode_json_map(Body) of
                {ok, #{<<"data">> := D}} when is_map(D) ->
                    case maps:get(<<"version">>, D, undefined) of
                        V when is_integer(V) -> #{<<"version">> => V};
                        _ -> #{}
                    end;
                _ ->
                    #{}
            end,
            {ok, Meta};
        Other ->
            map_http_error(<<"vault">>, Other)
    end.

vault_delete(Cfg, StoreId, SecretName) ->
    Path = primary_secret_path(StoreId, SecretName),
    Url = vault_kv2_url(Cfg, <<"data">>, Path),
    case http_json_request(delete, Url, vault_headers(Cfg), <<>>, Cfg) of
        {ok, Status, _} when Status =:= 200; Status =:= 204 ->
            ok;
        {ok, 404, _} ->
            {error, <<"not_found">>, <<"Secret '", SecretName/binary, "' not found in Vault">>};
        Other ->
            map_http_error(<<"vault">>, Other)
    end.

vault_list_stores(Cfg) ->
    Endpoint = maps:get(endpoint, Cfg),
    Mount = maps:get(mount, Cfg),
    Url = <<Endpoint/binary, "/v1/sys/mounts">>,
    case http_json_request(get, Url, vault_headers(Cfg), <<>>, Cfg) of
        {ok, 200, Body} ->
            case decode_json_map(Body) of
                {ok, Map} ->
                    MountsMap = case maps:get(<<"data">>, Map, undefined) of
                        D when is_map(D) -> D;
                        _ -> Map
                    end,
                    Stores = lists:sort(
                        fun(A, B) -> maps:get(<<"id">>, A) =< maps:get(<<"id">>, B) end,
                        maps:fold(
                            fun(K, V, Acc) ->
                                case is_map(V) andalso maps:get(<<"type">>, V, <<>>) =:= <<"kv">> of
                                    true ->
                                        Clean = string:trim(K, trailing, "/"),
                                        [#{<<"id">> => Clean, <<"name">> => Clean, <<"type">> => <<"kv">>} | Acc];
                                    false ->
                                        Acc
                                end
                            end,
                            [],
                            MountsMap
                        )
                    ),
                    case Stores of
                        [] -> {ok, [#{<<"id">> => Mount, <<"name">> => Mount, <<"type">> => <<"kv">>}]};
                        _ -> {ok, Stores}
                    end;
                _ ->
                    {ok, [#{<<"id">> => Mount, <<"name">> => Mount, <<"type">> => <<"kv">>}]}
            end;
        {ok, Status, _} when Status =:= 403; Status =:= 404 ->
            %% Vault policies often restrict /v1/sys/mounts; return configured mount.
            {ok, [#{<<"id">> => Mount, <<"name">> => Mount, <<"type">> => <<"kv">>}]};
        Other ->
            map_http_error(<<"vault">>, Other)
    end.

vault_list_secrets(Cfg, StoreId) ->
    SubPath = case is_default_store(StoreId) of
        true -> <<>>;
        false -> StoreId
    end,
    BaseUrl = vault_kv2_url(Cfg, <<"metadata">>, SubPath),
    Url = <<BaseUrl/binary, "?list=true">>,
    case http_json_request(get, Url, vault_headers(Cfg), <<>>, Cfg) of
        {ok, 200, Body} ->
            case decode_json_map(Body) of
                {ok, #{<<"data">> := #{<<"keys">> := Keys}}} when is_list(Keys) ->
                    {ok, [workerd_rpc_config:to_binary(K) || K <- Keys]};
                _ ->
                    {ok, []}
            end;
        {ok, 404, _} ->
            {ok, []};
        Other ->
            map_http_error(<<"vault">>, Other)
    end.

extract_vault_secret(Body, SecretName, FieldKey) ->
    case decode_json_map(Body) of
        {ok, Map} ->
            case maps:get(<<"data">>, Map, undefined) of
                #{<<"data">> := InnerData} = Wrapper when is_map(InnerData) ->
                    %% KV v2 format: {"data": {"data": {...}, "metadata": {...}}}
                    Meta = extract_vault_metadata(maps:get(<<"metadata">>, Wrapper, #{})),
                    case extract_value_from_kv_map(InnerData, SecretName, FieldKey) of
                        {ok, Val} -> {ok, Val, Meta};
                        not_found ->
                            {error, <<"not_found">>,
                             <<"Secret field not found in Vault KV v2 entry '", SecretName/binary, "'">>}
                    end;
                FlatData when is_map(FlatData) ->
                    %% KV v1 fallback: {"data": {...}}
                    case extract_value_from_kv_map(FlatData, SecretName, FieldKey) of
                        {ok, Val} -> {ok, Val, #{}};
                        not_found ->
                            {error, <<"not_found">>,
                             <<"Secret field not found in Vault entry '", SecretName/binary, "'">>}
                    end;
                _ ->
                    {error, <<"downstream_error">>, <<"Unexpected Vault response envelope">>}
            end;
        error ->
            {error, <<"downstream_error">>, <<"Invalid JSON returned by Vault">>}
    end.

extract_vault_metadata(MetaMap) when is_map(MetaMap) ->
    M0 = #{},
    M1 = case maps:get(<<"version">>, MetaMap, undefined) of
        V when is_integer(V) -> M0#{<<"version">> => V};
        _ -> M0
    end,
    case maps:get(<<"created_time">>, MetaMap, undefined) of
        CT when is_binary(CT), CT =/= <<>> -> M1#{<<"created_time">> => CT};
        _ -> M1
    end;
extract_vault_metadata(_) ->
    #{}.

vault_kv2_url(Cfg, Kind, <<>>) ->
    Endpoint = maps:get(endpoint, Cfg),
    Mount = encode_path_segments(maps:get(mount, Cfg)),
    <<Endpoint/binary, "/v1/", Mount/binary, "/", Kind/binary>>;
vault_kv2_url(Cfg, Kind, Path) ->
    Endpoint = maps:get(endpoint, Cfg),
    Mount = encode_path_segments(maps:get(mount, Cfg)),
    EncodedPath = encode_path_segments(Path),
    <<Endpoint/binary, "/v1/", Mount/binary, "/", Kind/binary, "/", EncodedPath/binary>>.

vault_headers(Cfg) ->
    Token = binary_to_list(maps:get(token, Cfg)),
    Base = [{"X-Vault-Token", Token}, {"Accept", "application/json"}],
    case maps:get(vault_namespace, Cfg, <<>>) of
        <<>> -> Base;
        Ns -> [{"X-Vault-Namespace", binary_to_list(Ns)} | Base]
    end.

%%%===================================================================
%%% 2. Kubernetes Secrets API Connector
%%%===================================================================

k8s_get(Cfg, StoreId, SecretName, FieldKey) ->
    Ns = maps:get(namespace, Cfg),
    case is_default_store(StoreId) of
        false ->
            %% Pattern A: StoreId is the K8s Secret name and SecretName is a key inside data/stringData.
            UrlA = k8s_secret_url(Cfg, Ns, StoreId),
            case http_json_request(get, UrlA, bearer_headers(Cfg), <<>>, Cfg) of
                {ok, 200, Body} ->
                    KeyWanted = case FieldKey of
                        <<>> -> SecretName;
                        K -> K
                    end,
                    case extract_k8s_secret_value(Body, KeyWanted, false) of
                        {ok, Val, Meta} -> {ok, Val, Meta};
                        not_found -> k8s_get_by_secret_name(Cfg, Ns, SecretName, FieldKey)
                    end;
                {ok, 404, _} ->
                    k8s_get_by_secret_name(Cfg, Ns, SecretName, FieldKey);
                Other ->
                    map_http_error(<<"k8s">>, Other)
            end;
        true ->
            k8s_get_by_secret_name(Cfg, Ns, SecretName, FieldKey)
    end.

k8s_get_by_secret_name(Cfg, Ns, SecretName, FieldKey) ->
    Url = k8s_secret_url(Cfg, Ns, SecretName),
    case http_json_request(get, Url, bearer_headers(Cfg), <<>>, Cfg) of
        {ok, 200, Body} ->
            case extract_k8s_secret_value(Body, FieldKey, true) of
                {ok, Val, Meta} ->
                    {ok, Val, Meta};
                not_found ->
                    {error, <<"not_found">>,
                     <<"Secret key not found in Kubernetes Secret '", SecretName/binary, "'">>}
            end;
        {ok, 404, _} ->
            {error, <<"not_found">>,
             <<"Kubernetes Secret '", SecretName/binary, "' not found in namespace '", Ns/binary, "'">>};
        Other ->
            map_http_error(<<"k8s">>, Other)
    end.

k8s_put(Cfg, StoreId, SecretName, FieldKey, Value) ->
    Ns = maps:get(namespace, Cfg),
    {TargetName, DataKey} = case is_default_store(StoreId) of
        false ->
            {StoreId, case FieldKey of <<>> -> SecretName; K -> K end};
        true ->
            {SecretName, case FieldKey of <<>> -> <<"value">>; K -> K end}
    end,
    Obj = #{
        <<"apiVersion">> => <<"v1">>,
        <<"kind">> => <<"Secret">>,
        <<"metadata">> => #{<<"name">> => TargetName, <<"namespace">> => Ns},
        <<"type">> => <<"Opaque">>,
        <<"data">> => #{DataKey => base64:encode(Value)}
    },
    ReqBody = workerd_rpc_config:json_encode(Obj),
    PutUrl = k8s_secret_url(Cfg, Ns, TargetName),
    case http_json_request(put, PutUrl, bearer_headers(Cfg), ReqBody, Cfg) of
        {ok, Status, _} when Status =:= 200; Status =:= 201 ->
            {ok, #{<<"namespace">> => Ns, <<"k8s_secret">> => TargetName}};
        {ok, 404, _} ->
            CreateUrl = k8s_secrets_collection_url(Cfg, Ns),
            case http_json_request(post, CreateUrl, bearer_headers(Cfg), ReqBody, Cfg) of
                {ok, Status2, _} when Status2 =:= 200; Status2 =:= 201 ->
                    {ok, #{<<"namespace">> => Ns, <<"k8s_secret">> => TargetName}};
                Other2 ->
                    map_http_error(<<"k8s">>, Other2)
            end;
        Other ->
            map_http_error(<<"k8s">>, Other)
    end.

k8s_delete(Cfg, _StoreId, SecretName) ->
    Ns = maps:get(namespace, Cfg),
    Url = k8s_secret_url(Cfg, Ns, SecretName),
    case http_json_request(delete, Url, bearer_headers(Cfg), <<>>, Cfg) of
        {ok, Status, _} when Status =:= 200; Status =:= 202; Status =:= 204 ->
            ok;
        {ok, 404, _} ->
            {error, <<"not_found">>,
             <<"Kubernetes Secret '", SecretName/binary, "' not found in namespace '", Ns/binary, "'">>};
        Other ->
            map_http_error(<<"k8s">>, Other)
    end.

k8s_list_stores(Cfg) ->
    Endpoint = maps:get(endpoint, Cfg),
    Ns = maps:get(namespace, Cfg),
    Url = <<Endpoint/binary, "/api/v1/namespaces">>,
    case http_json_request(get, Url, bearer_headers(Cfg), <<>>, Cfg) of
        {ok, 200, Body} ->
            case decode_json_map(Body) of
                {ok, #{<<"items">> := Items}} when is_list(Items) ->
                    Stores = [
                        #{<<"id">> => Name, <<"name">> => Name, <<"provider">> => <<"k8s">>}
                        || Item <- Items,
                           is_map(Item),
                           Meta <- [maps:get(<<"metadata">>, Item, #{})],
                           is_map(Meta),
                           Name <- [workerd_rpc_config:to_binary(maps:get(<<"name">>, Meta, <<>>))],
                           Name =/= <<>>
                    ],
                    {ok, Stores};
                _ ->
                    {ok, [#{<<"id">> => Ns, <<"name">> => Ns, <<"provider">> => <<"k8s">>}]}
            end;
        {ok, Status, _} when Status =:= 403; Status =:= 404 ->
            {ok, [#{<<"id">> => Ns, <<"name">> => Ns, <<"provider">> => <<"k8s">>}]};
        Other ->
            map_http_error(<<"k8s">>, Other)
    end.

k8s_list_secrets(Cfg, StoreId) ->
    Ns = maps:get(namespace, Cfg),
    case is_default_store(StoreId) of
        false ->
            %% If StoreId matches a K8s Secret, list keys inside that Secret; else list all Secrets in ns.
            Url = k8s_secret_url(Cfg, Ns, StoreId),
            case http_json_request(get, Url, bearer_headers(Cfg), <<>>, Cfg) of
                {ok, 200, Body} ->
                    case decode_json_map(Body) of
                        {ok, Map} ->
                            DataKeys = maps:keys(workerd_rpc_config:ensure_map(maps:get(<<"data">>, Map, #{}))),
                            StrKeys = maps:keys(workerd_rpc_config:ensure_map(maps:get(<<"stringData">>, Map, #{}))),
                            {ok, lists:usort(DataKeys ++ StrKeys)};
                        _ ->
                            {ok, []}
                    end;
                {ok, 404, _} ->
                    k8s_list_all_secrets(Cfg, Ns);
                Other ->
                    map_http_error(<<"k8s">>, Other)
            end;
        true ->
            k8s_list_all_secrets(Cfg, Ns)
    end.

k8s_list_all_secrets(Cfg, Ns) ->
    Url = k8s_secrets_collection_url(Cfg, Ns),
    case http_json_request(get, Url, bearer_headers(Cfg), <<>>, Cfg) of
        {ok, 200, Body} ->
            case decode_json_map(Body) of
                {ok, #{<<"items">> := Items}} when is_list(Items) ->
                    Names = [
                        Name
                        || Item <- Items,
                           is_map(Item),
                           Meta <- [maps:get(<<"metadata">>, Item, #{})],
                           is_map(Meta),
                           Name <- [workerd_rpc_config:to_binary(maps:get(<<"name">>, Meta, <<>>))],
                           Name =/= <<>>
                    ],
                    {ok, lists:usort(Names)};
                _ ->
                    {ok, []}
            end;
        Other ->
            map_http_error(<<"k8s">>, Other)
    end.

extract_k8s_secret_value(Body, FieldKey, AllowFallback) ->
    case decode_json_map(Body) of
        {ok, Map} ->
            Meta = case maps:get(<<"metadata">>, Map, #{}) of
                M when is_map(M) ->
                    M0 = #{},
                    case maps:get(<<"resourceVersion">>, M, undefined) of
                        RV when is_binary(RV), RV =/= <<>> -> M0#{<<"resource_version">> => RV};
                        _ -> M0
                    end;
                _ ->
                    #{}
            end,
            DataMap = workerd_rpc_config:ensure_map(maps:get(<<"data">>, Map, #{})),
            StringDataMap = workerd_rpc_config:ensure_map(maps:get(<<"stringData">>, Map, #{})),
            DecodedData = maps:map(fun(_K, V) -> maybe_base64_decode(workerd_rpc_config:to_binary(V)) end, DataMap),
            Merged = maps:merge(DecodedData, maps:map(fun(_K, V) -> workerd_rpc_config:to_binary(V) end, StringDataMap)),
            case AllowFallback of
                false ->
                    case maps:find(FieldKey, Merged) of
                        {ok, V} -> {ok, V, Meta};
                        error -> not_found
                    end;
                true ->
                    case extract_value_from_kv_map(Merged, FieldKey, FieldKey) of
                        {ok, V} -> {ok, V, Meta};
                        not_found -> not_found
                    end
            end;
        error ->
            not_found
    end.

k8s_secrets_collection_url(Cfg, Ns) ->
    Endpoint = maps:get(endpoint, Cfg),
    EncNs = encode_segment(Ns),
    <<Endpoint/binary, "/api/v1/namespaces/", EncNs/binary, "/secrets">>.

k8s_secret_url(Cfg, Ns, Name) ->
    Base = k8s_secrets_collection_url(Cfg, Ns),
    EncName = encode_segment(Name),
    <<Base/binary, "/", EncName/binary>>.

%%%===================================================================
%%% 3. Generic HTTP Secret Store Connector
%%%===================================================================

http_store_get(Cfg, StoreId, SecretName, FieldKey) ->
    Paths = candidate_secret_paths(StoreId, SecretName),
    http_store_get_try_paths(Cfg, Paths, SecretName, FieldKey).

http_store_get_try_paths(Cfg, [Path | Rest], SecretName, FieldKey) ->
    Endpoint = maps:get(endpoint, Cfg),
    Url = <<Endpoint/binary, "/secrets/", (encode_path_segments(Path))/binary>>,
    case http_json_request(get, Url, optional_bearer_headers(Cfg), <<>>, Cfg) of
        {ok, 200, Body} ->
            extract_http_store_secret(Body, SecretName, FieldKey);
        {ok, 404, _} when Rest =/= [] ->
            http_store_get_try_paths(Cfg, Rest, SecretName, FieldKey);
        {ok, 404, _} ->
            {error, <<"not_found">>, <<"Secret '", SecretName/binary, "' not found in HTTP secrets store">>};
        Other ->
            map_http_error(<<"http">>, Other)
    end.

http_store_put(Cfg, StoreId, SecretName, FieldKey, Value) ->
    Endpoint = maps:get(endpoint, Cfg),
    Path = primary_secret_path(StoreId, SecretName),
    Url = <<Endpoint/binary, "/secrets/", (encode_path_segments(Path))/binary>>,
    BodyMap0 = #{
        <<"store_id">> => StoreId,
        <<"secret_name">> => SecretName,
        <<"value">> => Value
    },
    BodyMap = case FieldKey of
        <<>> -> BodyMap0;
        K -> BodyMap0#{<<"key">> => K}
    end,
    ReqBody = workerd_rpc_config:json_encode(BodyMap),
    case http_json_request(put, Url, optional_bearer_headers(Cfg), ReqBody, Cfg) of
        {ok, Status, _} when Status =:= 200; Status =:= 201; Status =:= 204 ->
            {ok, #{}};
        Other ->
            map_http_error(<<"http">>, Other)
    end.

http_store_delete(Cfg, StoreId, SecretName) ->
    Endpoint = maps:get(endpoint, Cfg),
    Path = primary_secret_path(StoreId, SecretName),
    Url = <<Endpoint/binary, "/secrets/", (encode_path_segments(Path))/binary>>,
    case http_json_request(delete, Url, optional_bearer_headers(Cfg), <<>>, Cfg) of
        {ok, Status, _} when Status =:= 200; Status =:= 204 ->
            ok;
        {ok, 404, _} ->
            {error, <<"not_found">>, <<"Secret '", SecretName/binary, "' not found in HTTP secrets store">>};
        Other ->
            map_http_error(<<"http">>, Other)
    end.

http_store_list_stores(Cfg) ->
    Endpoint = maps:get(endpoint, Cfg),
    Url = <<Endpoint/binary, "/stores">>,
    case http_json_request(get, Url, optional_bearer_headers(Cfg), <<>>, Cfg) of
        {ok, 200, Body} ->
            case decode_json_map(Body) of
                {ok, #{<<"stores">> := Stores}} when is_list(Stores) -> {ok, Stores};
                {ok, #{<<"result">> := #{<<"stores">> := Stores}}} when is_list(Stores) -> {ok, Stores};
                _ -> {ok, []}
            end;
        {ok, 404, _} ->
            {ok, [#{<<"id">> => <<"default">>, <<"name">> => <<"default">>, <<"provider">> => <<"http">>}]};
        Other ->
            map_http_error(<<"http">>, Other)
    end.

http_store_list_secrets(Cfg, StoreId) ->
    Endpoint = maps:get(endpoint, Cfg),
    Url = case is_default_store(StoreId) of
        true -> <<Endpoint/binary, "/secrets">>;
        false -> <<Endpoint/binary, "/secrets?store_id=", (encode_segment(StoreId))/binary>>
    end,
    case http_json_request(get, Url, optional_bearer_headers(Cfg), <<>>, Cfg) of
        {ok, 200, Body} ->
            case decode_json_map(Body) of
                {ok, #{<<"secrets">> := Secrets}} when is_list(Secrets) ->
                    {ok, [workerd_rpc_config:to_binary(S) || S <- Secrets]};
                {ok, #{<<"keys">> := Keys}} when is_list(Keys) ->
                    {ok, [workerd_rpc_config:to_binary(K) || K <- Keys]};
                _ ->
                    {ok, []}
            end;
        {ok, 404, _} ->
            {ok, []};
        Other ->
            map_http_error(<<"http">>, Other)
    end.

extract_http_store_secret(Body, SecretName, FieldKey) ->
    case decode_json_map(Body) of
        {ok, Map} ->
            VersionMeta = case maps:get(<<"version">>, Map, undefined) of
                undefined -> #{};
                V -> #{<<"version">> => V}
            end,
            Candidate = case maps:get(<<"result">>, Map, undefined) of
                R when is_map(R) -> R;
                _ ->
                    case maps:get(<<"data">>, Map, undefined) of
                        D when is_map(D) -> D;
                        _ -> Map
                    end
            end,
            case extract_value_from_kv_map(Candidate, SecretName, FieldKey) of
                {ok, Val} -> {ok, Val, VersionMeta};
                not_found ->
                    case maps:find(<<"secret">>, Candidate) of
                        {ok, S} -> {ok, workerd_rpc_config:to_binary(S), VersionMeta};
                        error ->
                            {error, <<"not_found">>,
                             <<"Secret value missing in HTTP store response for '", SecretName/binary, "'">>}
                    end
            end;
        error ->
            %% Plaintext body fallback for simple HTTP secret servers
            {ok, Body, #{}}
    end.

%%%===================================================================
%%% 4. Azure Key Vault Connector
%%%===================================================================

azure_get(Cfg, _StoreId, SecretName) ->
    Endpoint = maps:get(endpoint, Cfg),
    Url = <<Endpoint/binary, "/secrets/", (encode_segment(SecretName))/binary,
            "?api-version=", ?AZURE_API_VERSION/binary>>,
    case http_json_request(get, Url, bearer_headers(Cfg), <<>>, Cfg) of
        {ok, 200, Body} ->
            case decode_json_map(Body) of
                {ok, #{<<"value">> := Val} = Map} ->
                    Meta = case maps:get(<<"id">>, Map, undefined) of
                        Id when is_binary(Id) -> #{<<"secret_id">> => Id};
                        _ -> #{}
                    end,
                    {ok, workerd_rpc_config:to_binary(Val), Meta};
                _ ->
                    {error, <<"downstream_error">>, <<"Unexpected Azure Key Vault response">>}
            end;
        {ok, 404, _} ->
            {error, <<"not_found">>, <<"Secret '", SecretName/binary, "' not found in Azure Key Vault">>};
        Other ->
            map_http_error(<<"azure_key_vault">>, Other)
    end.

azure_put(Cfg, SecretName, Value) ->
    Endpoint = maps:get(endpoint, Cfg),
    Url = <<Endpoint/binary, "/secrets/", (encode_segment(SecretName))/binary,
            "?api-version=", ?AZURE_API_VERSION/binary>>,
    ReqBody = workerd_rpc_config:json_encode(#{<<"value">> => Value}),
    case http_json_request(put, Url, bearer_headers(Cfg), ReqBody, Cfg) of
        {ok, Status, _} when Status =:= 200; Status =:= 201 ->
            {ok, #{}};
        Other ->
            map_http_error(<<"azure_key_vault">>, Other)
    end.

azure_delete(Cfg, SecretName) ->
    Endpoint = maps:get(endpoint, Cfg),
    Url = <<Endpoint/binary, "/secrets/", (encode_segment(SecretName))/binary,
            "?api-version=", ?AZURE_API_VERSION/binary>>,
    case http_json_request(delete, Url, bearer_headers(Cfg), <<>>, Cfg) of
        {ok, Status, _} when Status =:= 200; Status =:= 202; Status =:= 204 ->
            ok;
        {ok, 404, _} ->
            {error, <<"not_found">>, <<"Secret '", SecretName/binary, "' not found in Azure Key Vault">>};
        Other ->
            map_http_error(<<"azure_key_vault">>, Other)
    end.

azure_list_secrets(Cfg) ->
    Endpoint = maps:get(endpoint, Cfg),
    Url = <<Endpoint/binary, "/secrets?api-version=", ?AZURE_API_VERSION/binary>>,
    case http_json_request(get, Url, bearer_headers(Cfg), <<>>, Cfg) of
        {ok, 200, Body} ->
            case decode_json_map(Body) of
                {ok, #{<<"value">> := Items}} when is_list(Items) ->
                    Names = [
                        lists:last(binary:split(Id, <<"/">>, [global]))
                        || Item <- Items,
                           is_map(Item),
                           Id <- [workerd_rpc_config:to_binary(maps:get(<<"id">>, Item, <<>>))],
                           Id =/= <<>>
                    ],
                    {ok, Names};
                _ ->
                    {ok, []}
            end;
        Other ->
            map_http_error(<<"azure_key_vault">>, Other)
    end.

%%%===================================================================
%%% Configuration & Downstream Guard
%%%===================================================================

with_configured_downstream(Payload, Meta, Fun) ->
    Cfg = apply_payload_overrides(resolve_config(Meta), Payload),
    case is_configured(Cfg) of
        false ->
            {error, <<"downstream_not_configured">>, unconfigured_message(Cfg)};
        true ->
            ensure_cache_table(),
            Fun(Cfg)
    end.

resolve_config(Meta) ->
    MetaCfg = case maps:get(<<"config">>, Meta, undefined) of
        M when is_map(M) -> M;
        _ -> workerd_rpc_config:binding_config(<<"secrets_store">>)
    end,
    RawProvider = first_non_empty_bin([
        env_bin("BINDING_SECRETS_STORE_PROVIDER"),
        map_bin(MetaCfg, [<<"provider">>])
    ], <<"vault">>),
    Provider = normalize_provider(RawProvider),
    RawEndpoint = first_non_empty_bin([
        env_bin("BINDING_SECRETS_STORE_ENDPOINT"),
        map_bin(MetaCfg, [<<"endpoint">>])
    ], <<>>),
    Endpoint = string:trim(RawEndpoint, trailing, "/"),
    Token = first_non_empty_bin([
        env_bin("BINDING_SECRETS_STORE_TOKEN"),
        map_bin(MetaCfg, [<<"token">>])
    ], <<>>),
    Mount = string:trim(first_non_empty_bin([
        env_bin("BINDING_SECRETS_STORE_MOUNT"),
        map_bin(MetaCfg, [<<"mount">>])
    ], ?DEFAULT_MOUNT), both, "/"),
    Namespace = first_non_empty_bin([
        env_bin("BINDING_SECRETS_STORE_NAMESPACE"),
        map_bin(MetaCfg, [<<"namespace">>])
    ], ?DEFAULT_NAMESPACE),
    VaultNamespace = first_non_empty_bin([
        env_bin("BINDING_SECRETS_STORE_VAULT_NAMESPACE"),
        map_bin(MetaCfg, [<<"vault_namespace">>, <<"vaultNamespace">>])
    ], <<>>),
    CacheTtlMs = max(0, resolve_int(
        "BINDING_SECRETS_STORE_CACHE_TTL_MS",
        MetaCfg,
        [<<"cache_ttl_ms">>, <<"cacheTtlMs">>],
        ?DEFAULT_CACHE_TTL_MS
    )),
    TimeoutMs = max(500, resolve_int(
        "BINDING_SECRETS_STORE_TIMEOUT_MS",
        MetaCfg,
        [<<"timeout_ms">>, <<"timeoutMs">>],
        ?DEFAULT_TIMEOUT_MS
    )),
    #{
        provider => Provider,
        endpoint => Endpoint,
        token => Token,
        mount => case Mount of <<>> -> ?DEFAULT_MOUNT; _ -> Mount end,
        namespace => Namespace,
        vault_namespace => VaultNamespace,
        cache_ttl_ms => CacheTtlMs,
        timeout_ms => TimeoutMs
    }.

apply_payload_overrides(Cfg, Payload) ->
    Cfg1 = case map_bin(Payload, [<<"mount">>]) of
        <<>> -> Cfg;
        M -> Cfg#{mount => string:trim(M, both, "/")}
    end,
    case map_bin(Payload, [<<"namespace">>]) of
        <<>> -> Cfg1;
        Ns -> Cfg1#{namespace => Ns}
    end.

is_configured(#{endpoint := <<>>}) ->
    false;
is_configured(#{provider := <<"http">>, endpoint := Endpoint}) when Endpoint =/= <<>> ->
    true;
is_configured(#{endpoint := Endpoint, token := Token}) ->
    Endpoint =/= <<>> andalso Token =/= <<>>.

unconfigured_message(#{endpoint := <<>>}) ->
    <<"Secrets Store downstream endpoint is not configured. ", (downstream_hint())/binary>>;
unconfigured_message(#{provider := Provider, token := <<>>}) ->
    <<"Secrets Store downstream token (BINDING_SECRETS_STORE_TOKEN) is not configured for provider '",
      Provider/binary, "'. ", (downstream_hint())/binary>>;
unconfigured_message(_) ->
    downstream_hint().

downstream_hint() ->
    <<"Configure bindings.secrets_store.{provider,endpoint,tokenSecretRef} in Helm values.yaml "
      "or set BINDING_SECRETS_STORE_PROVIDER (vault|k8s|http|azure_key_vault), "
      "BINDING_SECRETS_STORE_ENDPOINT, and BINDING_SECRETS_STORE_TOKEN "
      "(optional: BINDING_SECRETS_STORE_MOUNT, BINDING_SECRETS_STORE_NAMESPACE, BINDING_SECRETS_STORE_CACHE_TTL_MS)">>.

normalize_provider(Raw) ->
    case string:lowercase(string:trim(Raw)) of
        <<"vault">> -> <<"vault">>;
        <<"hashicorp_vault">> -> <<"vault">>;
        <<"k8s">> -> <<"k8s">>;
        <<"kubernetes">> -> <<"k8s">>;
        <<"http">> -> <<"http">>;
        <<"generic">> -> <<"http">>;
        <<"azure_key_vault">> -> <<"azure_key_vault">>;
        <<"azure">> -> <<"azure_key_vault">>;
        Other -> Other
    end.

%%%===================================================================
%%% ETS Short-TTL Cache
%%%===================================================================

ensure_cache_table() ->
    case ets:whereis(?CACHE_TAB) of
        undefined ->
            try
                ets:new(?CACHE_TAB, [named_table, public, set, {read_concurrency, true}])
            catch
                error:badarg -> ok
            end;
        _ ->
            ok
    end.

cache_key(Cfg, StoreId, SecretName, FieldKey) ->
    {
        maps:get(provider, Cfg),
        maps:get(endpoint, Cfg),
        maps:get(mount, Cfg),
        maps:get(namespace, Cfg),
        StoreId,
        SecretName,
        FieldKey
    }.

cache_lookup(Key) ->
    case ets:whereis(?CACHE_TAB) of
        undefined ->
            miss;
        _ ->
            NowMs = erlang:monotonic_time(millisecond),
            case ets:lookup(?CACHE_TAB, Key) of
                [{Key, Value, Meta, ExpiresAtMs}] when ExpiresAtMs > NowMs ->
                    {hit, Value, Meta};
                [{Key, _, _, _}] ->
                    ets:delete(?CACHE_TAB, Key),
                    miss;
                [] ->
                    miss
            end
    end.

cache_store(Key, Value, Meta, TtlMs) ->
    ensure_cache_table(),
    ExpiresAtMs = erlang:monotonic_time(millisecond) + TtlMs,
    true = ets:insert(?CACHE_TAB, {Key, Value, Meta, ExpiresAtMs}),
    ok.

cache_invalidate(Cfg, StoreId, SecretName) ->
    case ets:whereis(?CACHE_TAB) of
        undefined ->
            ok;
        _ ->
            Provider = maps:get(provider, Cfg),
            Endpoint = maps:get(endpoint, Cfg),
            Mount = maps:get(mount, Cfg),
            Namespace = maps:get(namespace, Cfg),
            ets:match_delete(?CACHE_TAB, {{Provider, Endpoint, Mount, Namespace, StoreId, SecretName, '_'}, '_', '_', '_'}),
            ok
    end.

count_live_cache_entries() ->
    case ets:whereis(?CACHE_TAB) of
        undefined ->
            0;
        _ ->
            NowMs = erlang:monotonic_time(millisecond),
            ets:foldl(
                fun({_K, _V, _M, Exp}, Acc) when Exp > NowMs -> Acc + 1;
                   (_, Acc) -> Acc
                end,
                0,
                ?CACHE_TAB
            )
    end.

%%%===================================================================
%%% HTTP & Parsing Helpers
%%%===================================================================

http_json_request(Method, UrlBin, Headers, BodyBin, Cfg) ->
    _ = application:ensure_all_started(inets),
    _ = application:ensure_all_started(ssl),
    Url = binary_to_list(UrlBin),
    Timeout = maps:get(timeout_ms, Cfg, ?DEFAULT_TIMEOUT_MS),
    HttpOpts = [{timeout, Timeout}, {connect_timeout, min(5000, Timeout)}],
    Req = case Method of
        get -> {Url, Headers};
        delete -> {Url, Headers};
        head -> {Url, Headers};
        _ -> {Url, Headers, "application/json", BodyBin}
    end,
    case httpc:request(Method, Req, HttpOpts, [{body_format, binary}]) of
        {ok, {{_, Status, _}, _RespHeaders, RespBody}} ->
            {ok, Status, RespBody};
        {error, Reason} ->
            {error, {transport, Reason}}
    end.

map_http_error(Provider, {ok, Status, _Body}) when Status =:= 401; Status =:= 403 ->
    {error, <<"downstream_unauthorized">>,
     <<"Secrets Store provider '", Provider/binary, "' rejected credentials (HTTP ",
       (integer_to_binary(Status))/binary, ")">>};
map_http_error(Provider, {ok, Status, _Body}) ->
    {error, <<"downstream_error">>,
     <<"Secrets Store provider '", Provider/binary, "' returned HTTP ",
       (integer_to_binary(Status))/binary>>};
map_http_error(Provider, {error, {transport, Reason}}) ->
    ReasonBin = workerd_rpc_config:to_binary(Reason),
    {error, <<"downstream_unreachable">>,
     <<"Failed to reach Secrets Store provider '", Provider/binary, "': ", ReasonBin/binary>>}.

bearer_headers(Cfg) ->
    Token = binary_to_list(maps:get(token, Cfg)),
    [{"Authorization", "Bearer " ++ Token}, {"Accept", "application/json"}].

optional_bearer_headers(Cfg) ->
    case maps:get(token, Cfg, <<>>) of
        <<>> -> [{"Accept", "application/json"}];
        Token -> [{"Authorization", "Bearer " ++ binary_to_list(Token)}, {"Accept", "application/json"}]
    end.

extract_secret_name(Payload) ->
    map_bin(Payload, [<<"secret_name">>, <<"secretName">>, <<"name">>]).

extract_store_id(Payload) ->
    map_bin(Payload, [<<"store_id">>, <<"storeId">>, <<"store">>]).

extract_field_key(Payload) ->
    map_bin(Payload, [<<"key">>, <<"field">>]).

is_default_store(<<>>) -> true;
is_default_store(<<"default">>) -> true;
is_default_store(_) -> false.

primary_secret_path(StoreId, SecretName) ->
    case is_default_store(StoreId) of
        true -> SecretName;
        false -> <<StoreId/binary, "/", SecretName/binary>>
    end.

candidate_secret_paths(StoreId, SecretName) ->
    case is_default_store(StoreId) of
        true -> [SecretName];
        false -> [<<StoreId/binary, "/", SecretName/binary>>, SecretName]
    end.

extract_value_from_kv_map(Map, SecretName, FieldKey) when is_map(Map) ->
    case FieldKey =/= <<>> andalso maps:find(FieldKey, Map) of
        {ok, V} ->
            {ok, workerd_rpc_config:to_binary(V)};
        _ ->
            case maps:find(<<"value">>, Map) of
                {ok, V} ->
                    {ok, workerd_rpc_config:to_binary(V)};
                error ->
                    case SecretName =/= <<>> andalso maps:find(SecretName, Map) of
                        {ok, V} ->
                            {ok, workerd_rpc_config:to_binary(V)};
                        _ ->
                            case maps:to_list(Map) of
                                [{_OnlyKey, OnlyVal}] ->
                                    {ok, workerd_rpc_config:to_binary(OnlyVal)};
                                [] ->
                                    not_found;
                                _ ->
                                    {ok, workerd_rpc_config:json_encode(Map)}
                            end
                    end
            end
    end;
extract_value_from_kv_map(_, _, _) ->
    not_found.

maybe_base64_decode(Bin) when is_binary(Bin) ->
    try
        base64:decode(Bin)
    catch
        _:_ -> Bin
    end.

decode_json_map(<<>>) ->
    error;
decode_json_map(Body) ->
    case workerd_rpc_config:json_decode(Body) of
        {ok, Map} when is_map(Map) -> {ok, Map};
        _ -> error
    end.

encode_path_segments(PathBin) ->
    Parts = [encode_segment(P) || P <- binary:split(PathBin, <<"/">>, [global]), P =/= <<>>],
    iolist_to_binary(lists:join(<<"/">>, Parts)).

encode_segment(SegBin) ->
    list_to_binary(uri_string:quote(binary_to_list(SegBin))).

env_bin(EnvKey) ->
    case os:getenv(EnvKey) of
        false -> <<>>;
        "" -> <<>>;
        Val -> string:trim(list_to_binary(Val))
    end.

map_bin(_Map, []) ->
    <<>>;
map_bin(Map, [K | Rest]) when is_map(Map) ->
    case maps:find(K, Map) of
        {ok, undefined} -> map_bin(Map, Rest);
        {ok, null} -> map_bin(Map, Rest);
        {ok, <<>>} -> map_bin(Map, Rest);
        {ok, ""} -> map_bin(Map, Rest);
        {ok, V} -> string:trim(workerd_rpc_config:to_binary(V));
        error -> map_bin(Map, Rest)
    end;
map_bin(_, _) ->
    <<>>.

first_non_empty_bin([], Default) ->
    Default;
first_non_empty_bin([<<>> | Rest], Default) ->
    first_non_empty_bin(Rest, Default);
first_non_empty_bin([Val | _], _Default) ->
    Val.

resolve_int(EnvKey, Map, Keys, Default) ->
    case env_bin(EnvKey) of
        <<>> ->
            case map_bin(Map, Keys) of
                <<>> -> Default;
                Val -> workerd_rpc_config:to_integer(Val, Default)
            end;
        Val ->
            workerd_rpc_config:to_integer(Val, Default)
    end.
