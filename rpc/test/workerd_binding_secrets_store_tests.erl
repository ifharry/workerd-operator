-module(workerd_binding_secrets_store_tests).
-include_lib("eunit/include/eunit.hrl").

%%%===================================================================
%%% Secrets Store Native Binding EUnit Suite
%%%===================================================================

secrets_store_test_() ->
    {setup,
     fun() ->
         clear_secrets_store_env(),
         _ = application:load(workerd_rpc),
         application:set_env(workerd_rpc, tcp_port, 0),
         application:set_env(workerd_rpc, http_port, 0),
         application:set_env(workerd_rpc, auth_token, <<>>),
         {ok, _} = application:ensure_all_started(workerd_rpc),
         {ok, _} = workerd_native_bindings:refresh(),
         #{http_port => workerd_rpc_http:port(), tcp_port => workerd_rpc_tcp:port()}
     end,
     fun(_Ctx) ->
         clear_secrets_store_env(),
         workerd_binding_secrets_store:clear_cache(),
         application:stop(workerd_rpc)
     end,
     fun(Ctx) ->
         [
             {"Auto-discovery, catalog metadata & 412 downstream_not_configured / 403 disabled",
              fun() -> test_discovery_and_guards(Ctx) end},
             {"HashiCorp Vault KV v2 live fetch, custom mount, TTL cache, put/delete invalidation & list",
              fun() -> test_vault_kv2_connector(Ctx) end},
             {"Kubernetes Secrets API live fetch (base64 decode), store/key lookup, put/delete & list",
              fun() -> test_k8s_secrets_connector(Ctx) end},
             {"Generic HTTP secret store live fetch, put, delete, list_stores & list_secrets",
              fun() -> test_generic_http_connector(Ctx) end},
             {"Azure Key Vault live fetch with Bearer auth",
              fun() -> test_azure_key_vault_connector(Ctx) end}
         ]
     end}.

%%%===================================================================
%%% 1. Discovery, Info & Downstream Guards
%%%===================================================================

test_discovery_and_guards(#{http_port := HttpPort}) ->
    clear_secrets_store_env(),
    workerd_binding_secrets_store:clear_cache(),
    try
        %% Plugin is auto-discovered by workerd_native_bindings
        {ok, Entry} = workerd_native_bindings:get_binding(<<"secrets_store">>),
        ?assertEqual(<<"secrets_store">>, maps:get(<<"key">>, Entry)),
        ?assertEqual(true, maps:get(<<"implemented">>, Entry)),
        ?assertEqual(true, maps:get(<<"requires_downstream">>, Entry)),
        ?assertEqual(false, maps:get(<<"downstream_configured">>, Entry)),
        ?assertEqual(<<"vault">>, maps:get(<<"downstream_provider">>, Entry)),
        ?assertNotEqual(<<>>, maps:get(<<"downstream_hint">>, Entry)),
        ?assertEqual([<<"secrets_store_secret">>], maps:get(<<"wrangler_types">>, Entry)),

        %% Also resolvable via wrangler type secrets_store_secret
        {ok, EntryByType} = workerd_native_bindings:get_binding(<<"secrets_store_secret">>),
        ?assertEqual(<<"secrets_store">>, maps:get(<<"key">>, EntryByType)),

        %% Calling any op while unconfigured returns HTTP 412 downstream_not_configured
        {412, UnconfGet} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get",
            #{<<"store_id">> => <<"store-1">>, <<"secret_name">> => <<"API_KEY">>}),
        ?assertEqual(false, maps:get(<<"ok">>, UnconfGet)),
        ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, UnconfGet))),

        {412, UnconfList} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/list_secrets", #{}),
        ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, UnconfList))),

        %% Endpoint set without token for Vault still returns 412 downstream_not_configured
        true = os:putenv("BINDING_SECRETS_STORE_PROVIDER", "vault"),
        true = os:putenv("BINDING_SECRETS_STORE_ENDPOINT", "http://127.0.0.1:8200"),
        {412, NoTok} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get",
            #{<<"secret_name">> => <<"API_KEY">>}),
        ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, NoTok))),

        %% Disabling binding via BINDING_SECRETS_STORE_ENABLED=false returns HTTP 403 binding_disabled
        true = os:putenv("BINDING_SECRETS_STORE_ENABLED", "false"),
        {403, DisResp} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get",
            #{<<"secret_name">> => <<"API_KEY">>}),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, DisResp)))
    after
        clear_secrets_store_env()
    end.

%%%===================================================================
%%% 2. HashiCorp Vault KV v2 Connector + Short TTL Cache
%%%===================================================================

test_vault_kv2_connector(#{http_port := HttpPort}) ->
    clear_secrets_store_env(),
    workerd_binding_secrets_store:clear_cache(),
    Tab = ets:new(mock_vault_tab, [public, set]),
    ets:insert(Tab, {hits, 0}),
    ets:insert(Tab, {{<<"app-kv">>, <<"STRIPE_KEY">>}, #{<<"value">> => <<"sk_live_initial_123">>, <<"version">> => 1}}),
    ets:insert(Tab, {{<<"app-kv">>, <<"prod-store/DB_PASS">>}, #{<<"value">> => <<"pg_super_secret">>, <<"version">> => 2}}),
    ExpectedToken = <<"s.vault-test-token">>,
    {MockPid, MockPort} = start_mock_http(fun(Method, Path, Query, Headers, Body) ->
        handle_mock_vault(Tab, ExpectedToken, Method, Path, Query, Headers, Body)
    end),
    try
        Endpoint = lists:flatten(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        true = os:putenv("BINDING_SECRETS_STORE_PROVIDER", "vault"),
        true = os:putenv("BINDING_SECRETS_STORE_ENDPOINT", Endpoint),
        true = os:putenv("BINDING_SECRETS_STORE_TOKEN", binary_to_list(ExpectedToken)),
        true = os:putenv("BINDING_SECRETS_STORE_MOUNT", "app-kv"),
        true = os:putenv("BINDING_SECRETS_STORE_CACHE_TTL_MS", "250"),

        %% Live catalog now reports downstream_configured=true
        {ok, Entry} = workerd_native_bindings:get_binding(<<"secrets_store">>),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, Entry)),
        ?assertEqual(<<"vault">>, maps:get(<<"downstream_provider">>, Entry)),

        %% 1. Fetch store-scoped secret: /v1/app-kv/data/prod-store/DB_PASS
        {200, R1} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get", #{
            <<"store_id">> => <<"prod-store">>,
            <<"secret_name">> => <<"DB_PASS">>
        }),
        ?assertEqual(true, maps:get(<<"ok">>, R1)),
        Res1 = maps:get(<<"result">>, R1),
        ?assertEqual(<<"pg_super_secret">>, maps:get(<<"value">>, Res1)),
        ?assertEqual(false, maps:get(<<"cached">>, Res1)),
        ?assertEqual(<<"vault">>, maps:get(<<"provider">>, Res1)),
        ?assertEqual(2, maps:get(<<"version">>, Res1)),
        ?assertEqual(1, get_hits(Tab)),

        %% 2. Second fetch hits short-TTL ETS cache (no additional Vault HTTP call!)
        {200, R2} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get", #{
            <<"store_id">> => <<"prod-store">>,
            <<"secret_name">> => <<"DB_PASS">>
        }),
        Res2 = maps:get(<<"result">>, R2),
        ?assertEqual(<<"pg_super_secret">>, maps:get(<<"value">>, Res2)),
        ?assertEqual(true, maps:get(<<"cached">>, Res2)),
        ?assertEqual(1, get_hits(Tab)),

        %% 3. Wait for short TTL (250ms) to expire -> re-fetches live from Vault
        timer:sleep(320),
        {200, R3} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get", #{
            <<"store_id">> => <<"prod-store">>,
            <<"secret_name">> => <<"DB_PASS">>
        }),
        ?assertEqual(false, maps:get(<<"cached">>, maps:get(<<"result">>, R3))),
        ?assertEqual(2, get_hits(Tab)),

        %% 4. Flat secret lookup with fallback when store_id path is 404 (/v1/app-kv/data/STRIPE_KEY)
        {200, RFlat} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get", #{
            <<"store_id">> => <<"any-store">>,
            <<"secret_name">> => <<"STRIPE_KEY">>
        }),
        ?assertEqual(<<"sk_live_initial_123">>, maps:get(<<"value">>, maps:get(<<"result">>, RFlat))),

        %% 5. Put updates Vault KV v2 and invalidates cache immediately
        {200, RPut} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/put", #{
            <<"store_id">> => <<"prod-store">>,
            <<"secret_name">> => <<"DB_PASS">>,
            <<"value">> => <<"pg_rotated_v3">>
        }),
        ?assertEqual(true, maps:get(<<"ok">>, maps:get(<<"result">>, RPut))),

        {200, RAfterPut} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get", #{
            <<"store_id">> => <<"prod-store">>,
            <<"secret_name">> => <<"DB_PASS">>
        }),
        ?assertEqual(<<"pg_rotated_v3">>, maps:get(<<"value">>, maps:get(<<"result">>, RAfterPut))),
        ?assertEqual(false, maps:get(<<"cached">>, maps:get(<<"result">>, RAfterPut))),

        %% 6. List stores & list secrets
        {200, RStores} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/list_stores", #{}),
        Stores = maps:get(<<"stores">>, maps:get(<<"result">>, RStores)),
        ?assert(lists:any(fun(S) -> maps:get(<<"id">>, S) =:= <<"app-kv">> end, Stores)),

        {200, RSecrets} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/list_secrets", #{}),
        Secrets = maps:get(<<"secrets">>, maps:get(<<"result">>, RSecrets)),
        ?assert(lists:member(<<"STRIPE_KEY">>, Secrets)),

        %% 7. Delete removes from Vault and invalidates cache -> subsequent get returns 404 not_found
        {200, RDel} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/delete", #{
            <<"store_id">> => <<"prod-store">>,
            <<"secret_name">> => <<"DB_PASS">>
        }),
        ?assertEqual(true, maps:get(<<"deleted">>, maps:get(<<"result">>, RDel))),

        {404, RNotFound} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get", #{
            <<"store_id">> => <<"prod-store">>,
            <<"secret_name">> => <<"DB_PASS">>
        }),
        ?assertEqual(<<"not_found">>, maps:get(<<"code">>, maps:get(<<"error">>, RNotFound))),

        %% 8. Bad Vault token -> downstream_unauthorized
        true = os:putenv("BINDING_SECRETS_STORE_TOKEN", "s.wrong-token"),
        {400, RUnauth} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get", #{
            <<"secret_name">> => <<"STRIPE_KEY">>,
            <<"bypass_cache">> => true
        }),
        ?assertEqual(<<"downstream_unauthorized">>, maps:get(<<"code">>, maps:get(<<"error">>, RUnauth)))
    after
        MockPid ! stop,
        ets:delete(Tab),
        clear_secrets_store_env(),
        workerd_binding_secrets_store:clear_cache()
    end.

%%%===================================================================
%%% 3. Kubernetes Secrets API Connector
%%%===================================================================

test_k8s_secrets_connector(#{http_port := HttpPort}) ->
    clear_secrets_store_env(),
    workerd_binding_secrets_store:clear_cache(),
    Tab = ets:new(mock_k8s_tab, [public, set]),
    ets:insert(Tab, {{<<"prod-ns">>, <<"account-store">>}, #{
        <<"apiVersion">> => <<"v1">>,
        <<"kind">> => <<"Secret">>,
        <<"metadata">> => #{<<"name">> => <<"account-store">>, <<"namespace">> => <<"prod-ns">>, <<"resourceVersion">> => <<"42">>},
        <<"data">> => #{
            <<"OPENAI_KEY">> => base64:encode(<<"sk-proj-k8s-secret">>),
            <<"JWT_SIGNING">> => base64:encode(<<"jwt-hmac-256-key">>)
        }
    }}),
    ets:insert(Tab, {{<<"prod-ns">>, <<"standalone-secret">>}, #{
        <<"apiVersion">> => <<"v1">>,
        <<"kind">> => <<"Secret">>,
        <<"metadata">> => #{<<"name">> => <<"standalone-secret">>, <<"namespace">> => <<"prod-ns">>},
        <<"data">> => #{<<"value">> => base64:encode(<<"standalone-val">>)}
    }}),
    K8sToken = <<"k8s-sa-jwt-token">>,
    {MockPid, MockPort} = start_mock_http(fun(Method, Path, Query, Headers, Body) ->
        handle_mock_k8s(Tab, K8sToken, Method, Path, Query, Headers, Body)
    end),
    try
        Endpoint = lists:flatten(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        true = os:putenv("BINDING_SECRETS_STORE_PROVIDER", "k8s"),
        true = os:putenv("BINDING_SECRETS_STORE_ENDPOINT", Endpoint),
        true = os:putenv("BINDING_SECRETS_STORE_TOKEN", binary_to_list(K8sToken)),
        true = os:putenv("BINDING_SECRETS_STORE_NAMESPACE", "prod-ns"),

        %% Pattern A: store_id = K8s Secret name, secret_name = key inside data (base64 decoded)
        {200, R1} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get", #{
            <<"store_id">> => <<"account-store">>,
            <<"secret_name">> => <<"OPENAI_KEY">>
        }),
        Res1 = maps:get(<<"result">>, R1),
        ?assertEqual(<<"sk-proj-k8s-secret">>, maps:get(<<"value">>, Res1)),
        ?assertEqual(<<"k8s">>, maps:get(<<"provider">>, Res1)),
        ?assertEqual(<<"42">>, maps:get(<<"resource_version">>, Res1)),

        %% Pattern B: standalone K8s Secret by secret_name
        {200, R2} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get", #{
            <<"secret_name">> => <<"standalone-secret">>
        }),
        ?assertEqual(<<"standalone-val">>, maps:get(<<"value">>, maps:get(<<"result">>, R2))),

        %% List secrets in store (returns keys inside K8s Secret)
        {200, RListKeys} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/list_secrets", #{
            <<"store_id">> => <<"account-store">>
        }),
        ?assertEqual([<<"JWT_SIGNING">>, <<"OPENAI_KEY">>], maps:get(<<"secrets">>, maps:get(<<"result">>, RListKeys))),

        %% Put new K8s Secret (404 on PUT -> POST create) and read it back
        {200, _} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/put", #{
            <<"secret_name">> => <<"newly-created">>,
            <<"value">> => <<"k8s-new-value">>
        }),
        {200, RNew} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get", #{
            <<"secret_name">> => <<"newly-created">>
        }),
        ?assertEqual(<<"k8s-new-value">>, maps:get(<<"value">>, maps:get(<<"result">>, RNew))),

        %% Delete K8s Secret
        {200, RDel} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/delete", #{
            <<"secret_name">> => <<"newly-created">>
        }),
        ?assertEqual(true, maps:get(<<"deleted">>, maps:get(<<"result">>, RDel))),
        {404, _} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get", #{
            <<"secret_name">> => <<"newly-created">>
        })
    after
        MockPid ! stop,
        ets:delete(Tab),
        clear_secrets_store_env(),
        workerd_binding_secrets_store:clear_cache()
    end.

%%%===================================================================
%%% 4. Generic HTTP Secret Store Connector
%%%===================================================================

test_generic_http_connector(#{http_port := HttpPort}) ->
    clear_secrets_store_env(),
    workerd_binding_secrets_store:clear_cache(),
    Tab = ets:new(mock_http_store_tab, [public, set]),
    ets:insert(Tab, {<<"s1/WEBHOOK_SECRET">>, <<"whsec_live_abc">>}),
    {MockPid, MockPort} = start_mock_http(fun(Method, Path, Query, Headers, Body) ->
        handle_mock_http_store(Tab, Method, Path, Query, Headers, Body)
    end),
    try
        Endpoint = lists:flatten(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        true = os:putenv("BINDING_SECRETS_STORE_PROVIDER", "http"),
        true = os:putenv("BINDING_SECRETS_STORE_ENDPOINT", Endpoint),
        true = os:putenv("BINDING_SECRETS_STORE_TOKEN", "http-bearer-tok"),

        {200, RGet} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get", #{
            <<"store_id">> => <<"s1">>,
            <<"secret_name">> => <<"WEBHOOK_SECRET">>
        }),
        ?assertEqual(<<"whsec_live_abc">>, maps:get(<<"value">>, maps:get(<<"result">>, RGet))),
        ?assertEqual(<<"http">>, maps:get(<<"provider">>, maps:get(<<"result">>, RGet))),

        {200, _} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/put", #{
            <<"store_id">> => <<"s1">>,
            <<"secret_name">> => <<"NEW_SECRET">>,
            <<"value">> => <<"val-999">>
        }),
        {200, RGet2} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get", #{
            <<"store_id">> => <<"s1">>,
            <<"secret_name">> => <<"NEW_SECRET">>
        }),
        ?assertEqual(<<"val-999">>, maps:get(<<"value">>, maps:get(<<"result">>, RGet2))),

        {200, RStores} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/list_stores", #{}),
        ?assertEqual(1, length(maps:get(<<"stores">>, maps:get(<<"result">>, RStores)))),

        {200, RSecrets} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/list_secrets", #{}),
        ?assertEqual(2, length(maps:get(<<"secrets">>, maps:get(<<"result">>, RSecrets)))),

        {200, _} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/delete", #{
            <<"store_id">> => <<"s1">>,
            <<"secret_name">> => <<"NEW_SECRET">>
        }),
        {404, _} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get", #{
            <<"store_id">> => <<"s1">>,
            <<"secret_name">> => <<"NEW_SECRET">>
        })
    after
        MockPid ! stop,
        ets:delete(Tab),
        clear_secrets_store_env(),
        workerd_binding_secrets_store:clear_cache()
    end.

%%%===================================================================
%%% 5. Azure Key Vault Connector
%%%===================================================================

test_azure_key_vault_connector(#{http_port := HttpPort}) ->
    clear_secrets_store_env(),
    workerd_binding_secrets_store:clear_cache(),
    {MockPid, MockPort} = start_mock_http(fun(Method, Path, _Query, Headers, _Body) ->
        Auth = maps:get(<<"authorization">>, Headers, <<>>),
        case {Method, Path, Auth} of
            {<<"GET">>, <<"/secrets/AZURE_CERT_KEY">>, <<"Bearer az-tok-1">>} ->
                json_mock_reply(200, #{
                    <<"value">> => <<"azure-secret-val">>,
                    <<"id">> => <<"https://kv.vault.azure.net/secrets/AZURE_CERT_KEY/v1">>
                });
            _ ->
                json_mock_reply(404, #{<<"error">> => <<"not_found">>})
        end
    end),
    try
        Endpoint = lists:flatten(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        true = os:putenv("BINDING_SECRETS_STORE_PROVIDER", "azure_key_vault"),
        true = os:putenv("BINDING_SECRETS_STORE_ENDPOINT", Endpoint),
        true = os:putenv("BINDING_SECRETS_STORE_TOKEN", "az-tok-1"),

        {200, R} = http_json(post, HttpPort, "/rpc/v1/native/secrets_store/get", #{
            <<"secret_name">> => <<"AZURE_CERT_KEY">>
        }),
        ?assertEqual(<<"azure-secret-val">>, maps:get(<<"value">>, maps:get(<<"result">>, R))),
        ?assertEqual(<<"azure_key_vault">>, maps:get(<<"provider">>, maps:get(<<"result">>, R)))
    after
        MockPid ! stop,
        clear_secrets_store_env(),
        workerd_binding_secrets_store:clear_cache()
    end.

%%%===================================================================
%%% Mock Downstream Server Handlers
%%%===================================================================

handle_mock_vault(Tab, ExpectedToken, Method, Path, Query, Headers, Body) ->
    ProvidedTok = maps:get(<<"x-vault-token">>, Headers, <<>>),
    case ProvidedTok =:= ExpectedToken of
        false ->
            json_mock_reply(403, #{<<"errors">> => [<<"permission denied">>]});
        true ->
            case {Method, Path} of
                {<<"GET">>, <<"/v1/sys/mounts">>} ->
                    json_mock_reply(200, #{
                        <<"data">> => #{
                            <<"app-kv/">> => #{<<"type">> => <<"kv">>, <<"options">> => #{<<"version">> => <<"2">>}},
                            <<"sys/">> => #{<<"type">> => <<"system">>}
                        }
                    });
                {<<"GET">>, <<"/v1/", Rest/binary>>} ->
                    case binary:split(Rest, <<"/">>, [global]) of
                        [Mount, <<"data">> | KeyParts] ->
                            _ = ets:update_counter(Tab, hits, {2, 1}),
                            SecretKey = iolist_to_binary(lists:join(<<"/">>, KeyParts)),
                            case ets:lookup(Tab, {Mount, SecretKey}) of
                                [{_, #{<<"value">> := Val, <<"version">> := Ver}}] ->
                                    json_mock_reply(200, #{
                                        <<"data">> => #{
                                            <<"data">> => #{<<"value">> => Val},
                                            <<"metadata">> => #{<<"version">> => Ver}
                                        }
                                    });
                                [] ->
                                    json_mock_reply(404, #{<<"errors">> => []})
                            end;
                        [Mount, <<"metadata">> | _] ->
                            case binary:match(Query, <<"list=true">>) =/= nomatch of
                                true ->
                                    Keys = [K || {{M, K}, _} <- ets:tab2list(Tab), M =:= Mount],
                                    json_mock_reply(200, #{<<"data">> => #{<<"keys">> => lists:sort(Keys)}});
                                false ->
                                    json_mock_reply(404, #{<<"errors">> => []})
                            end;
                        _ ->
                            json_mock_reply(404, #{<<"errors">> => []})
                    end;
                {<<"POST">>, <<"/v1/", Rest/binary>>} ->
                    case binary:split(Rest, <<"/">>, [global]) of
                        [Mount, <<"data">> | KeyParts] ->
                            SecretKey = iolist_to_binary(lists:join(<<"/">>, KeyParts)),
                            {ok, #{<<"data">> := DataMap}} = workerd_rpc_config:json_decode(Body),
                            Val = maps:get(<<"value">>, DataMap, <<>>),
                            NewVer = case ets:lookup(Tab, {Mount, SecretKey}) of
                                [{_, #{<<"version">> := V}}] -> V + 1;
                                [] -> 1
                            end,
                            ets:insert(Tab, {{Mount, SecretKey}, #{<<"value">> => Val, <<"version">> => NewVer}}),
                            json_mock_reply(200, #{<<"data">> => #{<<"version">> => NewVer}});
                        _ ->
                            json_mock_reply(404, #{<<"errors">> => []})
                    end;
                {<<"DELETE">>, <<"/v1/", Rest/binary>>} ->
                    case binary:split(Rest, <<"/">>, [global]) of
                        [Mount, <<"data">> | KeyParts] ->
                            SecretKey = iolist_to_binary(lists:join(<<"/">>, KeyParts)),
                            ets:delete(Tab, {Mount, SecretKey}),
                            {204, <<"">>};
                        _ ->
                            json_mock_reply(404, #{<<"errors">> => []})
                    end;
                _ ->
                    json_mock_reply(404, #{<<"errors">> => []})
            end
    end.

handle_mock_k8s(Tab, ExpectedToken, Method, Path, _Query, Headers, Body) ->
    ExpectedAuth = <<"Bearer ", ExpectedToken/binary>>,
    case maps:get(<<"authorization">>, Headers, <<>>) =:= ExpectedAuth of
        false ->
            json_mock_reply(401, #{<<"message">> => <<"Unauthorized">>});
        true ->
            case {Method, binary:split(Path, <<"/">>, [global])} of
                {<<"GET">>, [<<>>, <<"api">>, <<"v1">>, <<"namespaces">>, Ns, <<"secrets">>, Name]} ->
                    case ets:lookup(Tab, {Ns, Name}) of
                        [{_, Obj}] -> json_mock_reply(200, Obj);
                        [] -> json_mock_reply(404, #{<<"message">> => <<"NotFound">>})
                    end;
                {<<"GET">>, [<<>>, <<"api">>, <<"v1">>, <<"namespaces">>, Ns, <<"secrets">>]} ->
                    Items = [Obj || {{N, _}, Obj} <- ets:tab2list(Tab), N =:= Ns],
                    json_mock_reply(200, #{<<"items">> => Items});
                {<<"PUT">>, [<<>>, <<"api">>, <<"v1">>, <<"namespaces">>, Ns, <<"secrets">>, Name]} ->
                    case ets:lookup(Tab, {Ns, Name}) of
                        [{_, _}] ->
                            {ok, Obj} = workerd_rpc_config:json_decode(Body),
                            ets:insert(Tab, {{Ns, Name}, Obj}),
                            json_mock_reply(200, Obj);
                        [] ->
                            json_mock_reply(404, #{<<"message">> => <<"NotFound">>})
                    end;
                {<<"POST">>, [<<>>, <<"api">>, <<"v1">>, <<"namespaces">>, Ns, <<"secrets">>]} ->
                    {ok, Obj} = workerd_rpc_config:json_decode(Body),
                    Name = maps:get(<<"name">>, maps:get(<<"metadata">>, Obj)),
                    ets:insert(Tab, {{Ns, Name}, Obj}),
                    json_mock_reply(201, Obj);
                {<<"DELETE">>, [<<>>, <<"api">>, <<"v1">>, <<"namespaces">>, Ns, <<"secrets">>, Name]} ->
                    case ets:lookup(Tab, {Ns, Name}) of
                        [{_, _}] ->
                            ets:delete(Tab, {Ns, Name}),
                            json_mock_reply(200, #{<<"status">> => <<"Success">>});
                        [] ->
                            json_mock_reply(404, #{<<"message">> => <<"NotFound">>})
                    end;
                _ ->
                    json_mock_reply(404, #{<<"message">> => <<"NotFound">>})
            end
    end.

handle_mock_http_store(Tab, Method, Path, _Query, Headers, Body) ->
    case maps:get(<<"authorization">>, Headers, <<>>) of
        <<"Bearer http-bearer-tok">> ->
            case {Method, Path} of
                {<<"GET">>, <<"/stores">>} ->
                    json_mock_reply(200, #{<<"stores">> => [#{<<"id">> => <<"s1">>, <<"name">> => <<"Store 1">>}]});
                {<<"GET">>, <<"/secrets">>} ->
                    Keys = [K || {K, _} <- ets:tab2list(Tab)],
                    json_mock_reply(200, #{<<"secrets">> => lists:sort(Keys)});
                {<<"GET">>, <<"/secrets/", Key/binary>>} ->
                    case ets:lookup(Tab, Key) of
                        [{_, Val}] -> json_mock_reply(200, #{<<"value">> => Val});
                        [] -> json_mock_reply(404, #{<<"error">> => <<"not_found">>})
                    end;
                {<<"PUT">>, <<"/secrets/", Key/binary>>} ->
                    {ok, Map} = workerd_rpc_config:json_decode(Body),
                    ets:insert(Tab, {Key, maps:get(<<"value">>, Map)}),
                    json_mock_reply(200, #{<<"ok">> => true});
                {<<"DELETE">>, <<"/secrets/", Key/binary>>} ->
                    ets:delete(Tab, Key),
                    {204, <<>>};
                _ ->
                    json_mock_reply(404, #{<<"error">> => <<"not_found">>})
            end;
        _ ->
            json_mock_reply(401, #{<<"error">> => <<"unauthorized">>})
    end.

%%%===================================================================
%%% Lightweight Local HTTP Test Server & Helpers
%%%===================================================================

start_mock_http(HandlerFun) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(Listen),
    Pid = spawn_link(fun() -> mock_accept_loop(Listen, HandlerFun) end),
    {Pid, Port}.

mock_accept_loop(Listen, HandlerFun) ->
    receive
        stop ->
            gen_tcp:close(Listen),
            ok
    after 0 ->
        case gen_tcp:accept(Listen, 50) of
            {ok, Sock} ->
                spawn(fun() -> handle_mock_conn(Sock, HandlerFun) end),
                mock_accept_loop(Listen, HandlerFun);
            {error, timeout} ->
                mock_accept_loop(Listen, HandlerFun);
            {error, closed} ->
                ok
        end
    end.

handle_mock_conn(Sock, HandlerFun) ->
    try
        case read_http_request(Sock, <<>>) of
            {ok, Method, FullPath, Headers, Body} ->
                {Path, Query} = case binary:split(FullPath, <<"?">>) of
                    [P, Q] -> {P, Q};
                    [P] -> {P, <<>>}
                end,
                {Status, RespBody} = HandlerFun(Method, Path, Query, Headers, Body),
                StatusLine = io_lib:format("HTTP/1.1 ~p OK\r\n", [Status]),
                Resp = [
                    StatusLine,
                    "Content-Type: application/json\r\n",
                    io_lib:format("Content-Length: ~p\r\n", [byte_size(RespBody)]),
                    "Connection: close\r\n\r\n",
                    RespBody
                ],
                _ = gen_tcp:send(Sock, Resp);
            error ->
                ok
        end
    after
        gen_tcp:close(Sock)
    end.

read_http_request(Sock, Buf) ->
    case binary:split(Buf, <<"\r\n\r\n">>) of
        [HeadBin, Rest] ->
            [ReqLine | HdrLines] = binary:split(HeadBin, <<"\r\n">>, [global]),
            [Method, FullPath | _] = binary:split(ReqLine, <<" ">>, [global]),
            Headers = parse_headers(HdrLines, #{}),
            ContentLen = workerd_rpc_config:to_integer(maps:get(<<"content-length">>, Headers, <<"0">>), 0),
            Body = read_exact_body(Sock, Rest, ContentLen),
            {ok, Method, FullPath, Headers, Body};
        [_] ->
            case gen_tcp:recv(Sock, 0, 2000) of
                {ok, Chunk} -> read_http_request(Sock, <<Buf/binary, Chunk/binary>>);
                _ -> error
            end
    end.

read_exact_body(_Sock, Acc, Len) when byte_size(Acc) >= Len ->
    binary:part(Acc, 0, Len);
read_exact_body(Sock, Acc, Len) ->
    case gen_tcp:recv(Sock, 0, 2000) of
        {ok, Chunk} -> read_exact_body(Sock, <<Acc/binary, Chunk/binary>>, Len);
        _ -> Acc
    end.

parse_headers([], Acc) ->
    Acc;
parse_headers([Line | Rest], Acc) ->
    case binary:split(Line, <<":">>) of
        [K, V] ->
            parse_headers(Rest, Acc#{string:lowercase(string:trim(K)) => string:trim(V)});
        _ ->
            parse_headers(Rest, Acc)
    end.

json_mock_reply(Status, Map) ->
    {Status, workerd_rpc_config:json_encode(Map)}.

get_hits(Tab) ->
    [{hits, N}] = ets:lookup(Tab, hits),
    N.

http_json(post, Port, Path, BodyMap) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    Body = workerd_rpc_config:json_encode(BodyMap),
    {ok, {{_, Status, _}, _, RespBody}} =
        httpc:request(post, {Url, [], "application/json", Body}, [{timeout, 5000}], [{body_format, binary}]),
    {ok, Decoded} = workerd_rpc_config:json_decode(RespBody),
    {Status, Decoded}.

clear_secrets_store_env() ->
    Vars = [
        "BINDINGS_CONFIG_JSON",
        "BINDING_SECRETS_STORE_ENABLED",
        "BINDING_SECRETS_STORE_PROVIDER",
        "BINDING_SECRETS_STORE_ENDPOINT",
        "BINDING_SECRETS_STORE_TOKEN",
        "BINDING_SECRETS_STORE_MOUNT",
        "BINDING_SECRETS_STORE_NAMESPACE",
        "BINDING_SECRETS_STORE_VAULT_NAMESPACE",
        "BINDING_SECRETS_STORE_CACHE_TTL_MS",
        "BINDING_SECRETS_STORE_TIMEOUT_MS"
    ],
    lists:foreach(fun(V) -> _ = os:unsetenv(V) end, Vars),
    ok.
