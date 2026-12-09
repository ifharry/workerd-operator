-module(workerd_rpc_config).

-export([
    tcp_port/0,
    http_port/0,
    auth_token/0,
    check_auth/1,
    tail_ring_size/0,
    sse_keepalive_ms/0,
    discovery_interval_ms/0,
    peers/0,
    headless_service/0,
    node_prefix/0,
    %% Phase 4/5 POP, Anycast & Federation config
    pop_id/0,
    pop_name/0,
    pop_region/0,
    pop_coast/0,
    pop_role/0,
    pop_priority/0,
    pop_public_url/0,
    anycast_ips/0,
    anycast_domain/0,
    public_domain/0,
    simulated_wan_rtt_ms/0,
    %% Phase 6: 26-Binding Feature Gating & Config (BINDINGS_MATRIX.md §3)
    bindings_config/0,
    binding_config/1,
    is_binding_enabled/1,
    is_binding_enabled/2,
    federation_enabled/0,
    federation_token/0,
    check_federation_auth/1,
    federation_peers/0,
    federation_sync_interval_ms/0,
    federation_lease_ttl_ms/0,
    %% Pluggable Storage Backends (#51 / PROTOCOL.md §7.3)
    kv_backend/0,
    kv_redis_url/0,
    r2_backend/0,
    r2_require_backing_bucket/0,
    r2_data_dir/0,
    r2_default_s3/0,
    d1_backend/0,
    d1_data_dir/0,
    do_backend/0,
    do_data_dir/0,
    queue_backend/0,
    storage_backends/0,
    %% Runtime & JSON helpers
    otp_release/0,
    node_bin/0,
    record_start_time/0,
    uptime_ms/0,
    iso8601_now/0,
    iso8601_from_ms/1,
    json_encode/1,
    json_decode/1,
    to_binary/1,
    to_integer/2,
    ensure_map/1
]).

-define(START_TIME_KEY, {workerd_rpc, start_time_ms}).

tcp_port() ->
    get_int_env("RPC_TCP_PORT", tcp_port, 9090).

http_port() ->
    get_int_env("RPC_HTTP_PORT", http_port, 8081).

auth_token() ->
    case os:getenv("RPC_AUTH_TOKEN") of
        false ->
            to_binary(application:get_env(workerd_rpc, auth_token, <<>>));
        Val ->
            list_to_binary(string:trim(Val))
    end.

check_auth(Provided) ->
    check_secret(auth_token(), Provided).

tail_ring_size() ->
    get_int_env("RPC_TAIL_RING_SIZE", tail_ring_size, 200).

sse_keepalive_ms() ->
    get_int_env("RPC_SSE_KEEPALIVE_MS", sse_keepalive_ms, 15000).

discovery_interval_ms() ->
    get_int_env("RPC_DISCOVERY_INTERVAL_MS", discovery_interval_ms, 15000).

peers() ->
    case os:getenv("RPC_PEERS") of
        false ->
            application:get_env(workerd_rpc, peers, []);
        "" ->
            [];
        Raw ->
            Parts = [string:trim(P) || P <- string:split(Raw, ",", all)],
            [list_to_atom(P) || P <- Parts, P =/= ""]
    end.

headless_service() ->
    case first_non_empty_env(["RPC_HEADLESS_SERVICE", "ERLANG_PEER_DNS"]) of
        undefined ->
            application:get_env(workerd_rpc, headless_service, undefined);
        Svc ->
            Svc
    end.

node_prefix() ->
    case os:getenv("RPC_NODE_PREFIX") of
        false ->
            application:get_env(workerd_rpc, node_prefix, "workerd_rpc");
        "" ->
            "workerd_rpc";
        Prefix ->
            string:trim(Prefix)
    end.

%%%===================================================================
%%% Phase 4/5 POP, Anycast & Federation Configuration
%%%===================================================================

pop_id() ->
    case first_non_empty_env(["POP_ID"]) of
        undefined ->
            to_binary(application:get_env(workerd_rpc, pop_id, <<"pop-local">>));
        Val ->
            list_to_binary(Val)
    end.

pop_name() ->
    case first_non_empty_env(["POP_NAME"]) of
        undefined ->
            case application:get_env(workerd_rpc, pop_name, undefined) of
                undefined -> pop_id();
                <<>> -> pop_id();
                "" -> pop_id();
                Val -> to_binary(Val)
            end;
        Val ->
            list_to_binary(Val)
    end.

pop_region() ->
    case first_non_empty_env(["POP_REGION"]) of
        undefined ->
            to_binary(application:get_env(workerd_rpc, pop_region, <<"local">>));
        Val ->
            list_to_binary(Val)
    end.

pop_coast() ->
    case first_non_empty_env(["POP_COAST"]) of
        undefined ->
            to_binary(application:get_env(workerd_rpc, pop_coast, <<>>));
        Val ->
            string:lowercase(list_to_binary(Val))
    end.

pop_role() ->
    Raw = case first_non_empty_env(["POP_ROLE"]) of
        undefined ->
            to_binary(application:get_env(workerd_rpc, pop_role, <<"edge">>));
        Val ->
            list_to_binary(Val)
    end,
    case string:lowercase(string:trim(Raw)) of
        <<"primary_ingress">> -> <<"primary_ingress">>;
        <<"edge">> -> <<"edge">>;
        <<>> -> <<"edge">>;
        Other -> Other
    end.

pop_priority() ->
    get_int_env("POP_PRIORITY", pop_priority, 100).

pop_public_url() ->
    case first_non_empty_env(["POP_PUBLIC_URL", "PUBLIC_BASE_URL"]) of
        undefined ->
            to_binary(application:get_env(workerd_rpc, pop_public_url, <<>>));
        Val ->
            list_to_binary(Val)
    end.

anycast_ips() ->
    case first_non_empty_env(["ANYCAST_IPS", "ANYCAST_VIPS"]) of
        undefined ->
            case application:get_env(workerd_rpc, anycast_ips, []) of
                List when is_list(List) ->
                    parse_csv_binaries(List);
                Bin when is_binary(Bin) ->
                    parse_csv_binaries(Bin);
                _ ->
                    []
            end;
        Raw ->
            parse_csv_binaries(list_to_binary(Raw))
    end.

anycast_domain() ->
    case first_non_empty_env(["ANYCAST_DOMAIN"]) of
        undefined ->
            to_binary(application:get_env(workerd_rpc, anycast_domain, <<>>));
        Val ->
            list_to_binary(Val)
    end.

public_domain() ->
    case first_non_empty_env(["PUBLIC_DOMAIN", "ANYCAST_DOMAIN"]) of
        undefined ->
            case application:get_env(workerd_rpc, public_domain, <<>>) of
                <<>> -> anycast_domain();
                "" -> anycast_domain();
                undefined -> anycast_domain();
                Val -> to_binary(Val)
            end;
        Val ->
            list_to_binary(Val)
    end.

simulated_wan_rtt_ms() ->
    max(0, get_int_env("SIMULATED_WAN_RTT_MS", simulated_wan_rtt_ms, 0)).

%%%===================================================================
%%% Phase 6: 26-Binding Feature Gating & Config (BINDINGS_MATRIX.md §3)
%%%===================================================================

bindings_config() ->
    Base = case application:get_env(workerd_rpc, bindings_config, #{}) of
        M when is_map(M) -> normalize_bindings_cfg_map(M);
        _ -> #{}
    end,
    case first_non_empty_env(["BINDINGS_CONFIG_JSON"]) of
        undefined ->
            Base;
        Raw ->
            case json_decode(list_to_binary(Raw)) of
                {ok, Parsed} when is_map(Parsed) ->
                    maps:merge(Base, normalize_bindings_cfg_map(Parsed));
                _ ->
                    Base
            end
    end.

binding_config(Key) ->
    KeyBin = normalize_binding_key(Key),
    case maps:get(KeyBin, bindings_config(), #{}) of
        M when is_map(M) -> M;
        B when is_boolean(B) -> #{<<"enabled">> => B};
        _ -> #{}
    end.

is_binding_enabled(Key) ->
    is_binding_enabled(Key, true).

is_binding_enabled(Key, DefaultEnabled) when is_boolean(DefaultEnabled) ->
    KeyBin = normalize_binding_key(Key),
    EnvKey = "BINDING_" ++ string:uppercase(binary_to_list(KeyBin)) ++ "_ENABLED",
    case first_non_empty_env([EnvKey]) of
        undefined ->
            case maps:get(KeyBin, bindings_config(), undefined) of
                undefined ->
                    DefaultEnabled;
                Bool when is_boolean(Bool) ->
                    Bool;
                Cfg when is_map(Cfg) ->
                    parse_bool(maps:get(<<"enabled">>, Cfg, DefaultEnabled), DefaultEnabled);
                Other ->
                    parse_bool(Other, DefaultEnabled)
            end;
        Val ->
            parse_bool(Val, DefaultEnabled)
    end.

federation_enabled() ->
    case first_non_empty_env(["FEDERATION_ENABLED"]) of
        "true" -> true;
        "1" -> true;
        "false" -> false;
        "0" -> false;
        _ ->
            case application:get_env(workerd_rpc, federation_enabled, undefined) of
                true -> true;
                false -> false;
                _ -> federation_peers() =/= []
            end
    end.

federation_token() ->
    case first_non_empty_env(["FEDERATION_TOKEN", "FEDERATION_SECRET"]) of
        undefined ->
            to_binary(application:get_env(workerd_rpc, federation_token, <<>>));
        Val ->
            list_to_binary(Val)
    end.

check_federation_auth(Provided) ->
    check_secret(federation_token(), Provided).

federation_peers() ->
    case first_non_empty_env(["FEDERATION_PEERS"]) of
        undefined ->
            [normalize_peer(P) || P <- application:get_env(workerd_rpc, federation_peers, [])];
        Raw ->
            parse_federation_peers(list_to_binary(Raw))
    end.

federation_sync_interval_ms() ->
    case first_non_empty_env(["FEDERATION_SYNC_INTERVAL_MS"]) of
        undefined ->
            case first_non_empty_env(["FEDERATION_SYNC_INTERVAL_SEC"]) of
                undefined ->
                    application:get_env(workerd_rpc, federation_sync_interval_ms, 5000);
                Sec ->
                    max(200, to_integer(Sec, 5) * 1000)
            end;
        Ms ->
            max(100, to_integer(Ms, 5000))
    end.

federation_lease_ttl_ms() ->
    case first_non_empty_env(["FEDERATION_LEASE_TTL_MS"]) of
        undefined ->
            case first_non_empty_env(["FEDERATION_LEASE_TTL_SEC"]) of
                undefined ->
                    application:get_env(workerd_rpc, federation_lease_ttl_ms, 15000);
                Sec ->
                    max(500, to_integer(Sec, 15) * 1000)
            end;
        Ms ->
            max(300, to_integer(Ms, 15000))
    end.

%%%===================================================================
%%% Pluggable Storage Backends Configuration (PROTOCOL.md §7.3)
%%%===================================================================

kv_backend() ->
    get_bin_env(["KV_BACKEND"], kv_backend, <<"ets">>).

kv_redis_url() ->
    get_bin_env(["KV_REDIS_URL", "REDIS_URL"], kv_redis_url, <<>>).

r2_backend() ->
    get_bin_env(["R2_BACKEND"], r2_backend, <<"memory">>).

r2_require_backing_bucket() ->
    case first_non_empty_env(["R2_REQUIRE_BACKING_BUCKET"]) of
        "true" -> true;
        "1" -> true;
        "false" -> false;
        "0" -> false;
        _ -> application:get_env(workerd_rpc, r2_require_backing_bucket, false) =:= true
    end.

r2_data_dir() ->
    get_bin_env(["R2_DATA_DIR"], r2_data_dir, <<"/data/r2">>).

r2_default_s3() ->
    Endpoint = get_bin_env(["R2_S3_ENDPOINT"], r2_s3_endpoint, <<>>),
    Bucket = get_bin_env(["R2_S3_BUCKET"], r2_s3_bucket, <<>>),
    case Endpoint =/= <<>> andalso Bucket =/= <<>> of
        true ->
            #{
                <<"provider">> => <<"s3">>,
                <<"endpoint">> => Endpoint,
                <<"region">> => get_bin_env(["R2_S3_REGION"], r2_s3_region, <<"us-east-1">>),
                <<"backing_bucket">> => Bucket,
                <<"prefix">> => get_bin_env(["R2_S3_PREFIX"], r2_s3_prefix, <<>>),
                <<"access_key_id">> => get_bin_env(["R2_S3_ACCESS_KEY_ID"], r2_s3_access_key_id, <<>>),
                <<"secret_access_key">> => get_bin_env(["R2_S3_SECRET_ACCESS_KEY"], r2_s3_secret_access_key, <<>>)
            };
        false ->
            undefined
    end.

d1_backend() ->
    get_bin_env(["D1_BACKEND"], d1_backend, <<"memory">>).

d1_data_dir() ->
    get_bin_env(["D1_DATA_DIR"], d1_data_dir, <<"/data/d1">>).

do_backend() ->
    get_bin_env(["DO_BACKEND"], do_backend, <<"ets">>).

do_data_dir() ->
    get_bin_env(["DO_DATA_DIR"], do_data_dir, <<"/data/do">>).

queue_backend() ->
    get_bin_env(["QUEUE_BACKEND"], queue_backend, <<"ets">>).

storage_backends() ->
    #{
        <<"kv">> => #{
            <<"backend">> => kv_backend(),
            <<"redis_configured">> => kv_redis_url() =/= <<>>
        },
        <<"r2">> => #{
            <<"backend">> => r2_backend(),
            <<"require_backing_bucket">> => r2_require_backing_bucket(),
            <<"data_dir">> => r2_data_dir(),
            <<"default_s3_configured">> => r2_default_s3() =/= undefined
        },
        <<"d1">> => #{
            <<"backend">> => d1_backend(),
            <<"data_dir">> => d1_data_dir(),
            <<"sqlite3_available">> => os:find_executable("sqlite3") =/= false
        },
        <<"durable_objects">> => #{
            <<"backend">> => do_backend(),
            <<"data_dir">> => do_data_dir()
        },
        <<"queues">> => #{
            <<"backend">> => queue_backend(),
            <<"redis_configured">> => kv_redis_url() =/= <<>>
        }
    }.

get_bin_env(OsKeys, AppKey, Default) ->
    case first_non_empty_env(OsKeys) of
        undefined -> to_binary(application:get_env(workerd_rpc, AppKey, Default));
        Val -> list_to_binary(Val)
    end.

%%%===================================================================
%%% Runtime & JSON Helpers
%%%===================================================================

otp_release() ->
    list_to_binary(erlang:system_info(otp_release)).

node_bin() ->
    atom_to_binary(node(), utf8).

record_start_time() ->
    persistent_term:put(?START_TIME_KEY, erlang:monotonic_time(millisecond)),
    ok.

uptime_ms() ->
    Now = erlang:monotonic_time(millisecond),
    Start = persistent_term:get(?START_TIME_KEY, Now),
    max(0, Now - Start).

iso8601_now() ->
    iso8601_from_ms(erlang:system_time(millisecond)).

iso8601_from_ms(Ms) when is_integer(Ms), Ms > 0 ->
    list_to_binary(calendar:system_time_to_rfc3339(Ms, [{unit, millisecond}, {offset, "Z"}]));
iso8601_from_ms(_) ->
    <<>>.

json_encode(Term) ->
    iolist_to_binary(json:encode(sanitize_json(Term))).

json_decode(Bin) when is_binary(Bin) ->
    try
        {ok, json:decode(Bin)}
    catch
        Class:Reason ->
            {error, {invalid_json, Class, Reason}}
    end;
json_decode(List) when is_list(List) ->
    json_decode(iolist_to_binary(List)).

to_binary(V) when is_binary(V) -> V;
to_binary(V) when is_list(V) -> unicode:characters_to_binary(V);
to_binary(V) when is_atom(V) -> atom_to_binary(V, utf8);
to_binary(V) when is_integer(V) -> integer_to_binary(V);
to_binary(V) when is_float(V) -> float_to_binary(V, [short]);
to_binary(V) -> iolist_to_binary(io_lib:format("~p", [V])).

to_integer(V, _Default) when is_integer(V) ->
    V;
to_integer(V, Default) when is_binary(V) ->
    try binary_to_integer(string:trim(V))
    catch _:_ -> Default
    end;
to_integer(V, Default) when is_list(V) ->
    try list_to_integer(string:trim(V))
    catch _:_ -> Default
    end;
to_integer(_, Default) ->
    Default.

ensure_map(M) when is_map(M) -> M;
ensure_map(_) -> #{}.

%%%===================================================================
%%% Internal Helpers
%%%===================================================================

check_secret(<<>>, _Provided) ->
    ok;
check_secret(Expected, Provided) ->
    case Provided of
        undefined ->
            {error, unauthorized};
        Token when is_binary(Token) ->
            case constant_time_eq(Token, Expected) of
                true -> ok;
                false -> {error, unauthorized}
            end;
        Token when is_list(Token) ->
            check_secret(Expected, list_to_binary(Token));
        _ ->
            {error, unauthorized}
    end.

first_non_empty_env([]) ->
    undefined;
first_non_empty_env([Key | Rest]) ->
    case os:getenv(Key) of
        false -> first_non_empty_env(Rest);
        "" -> first_non_empty_env(Rest);
        Val -> string:trim(Val)
    end.

get_int_env(OsKey, AppKey, Default) ->
    case os:getenv(OsKey) of
        false ->
            application:get_env(workerd_rpc, AppKey, Default);
        "" ->
            application:get_env(workerd_rpc, AppKey, Default);
        Val ->
            to_integer(Val, Default)
    end.

parse_csv_binaries(Bin) when is_binary(Bin) ->
    Parts = [string:trim(P) || P <- binary:split(Bin, <<",">>, [global])],
    [P || P <- Parts, P =/= <<>>];
parse_csv_binaries(List) when is_list(List) ->
    case io_lib:printable_unicode_list(List) of
        true ->
            parse_csv_binaries(unicode:characters_to_binary(List));
        false ->
            [B || Item <- List, B <- [string:trim(to_binary(Item))], B =/= <<>>]
    end;
parse_csv_binaries(_) ->
    [].

parse_federation_peers(RawBin) ->
    Trimmed = string:trim(RawBin),
    case Trimmed of
        <<>> ->
            [];
        <<"[", _/binary>> ->
            case json_decode(Trimmed) of
                {ok, List} when is_list(List) ->
                    [normalize_peer(P) || P <- List];
                _ ->
                    []
            end;
        _ ->
            Parts = [string:trim(P) || P <- binary:split(Trimmed, <<",">>, [global])],
            [parse_peer_spec(P) || P <- Parts, P =/= <<>>]
    end.

parse_peer_spec(Spec) ->
    case binary:split(Spec, <<"=">>) of
        [IdPart, Endpoint] ->
            {Id, Region} = case binary:split(IdPart, <<"@">>) of
                [I, R] -> {I, R};
                [I] -> {I, <<"unknown">>}
            end,
            normalize_peer(#{<<"id">> => Id, <<"region">> => Region, <<"endpoint">> => Endpoint});
        [Endpoint] ->
            normalize_peer(#{<<"id">> => Endpoint, <<"endpoint">> => Endpoint})
    end.

normalize_peer(P) when is_map(P) ->
    Endpoint = to_binary(maps:get(<<"endpoint">>, P, maps:get(endpoint, P, <<>>))),
    Id = to_binary(maps:get(<<"id">>, P, maps:get(id, P, Endpoint))),
    Region = to_binary(maps:get(<<"region">>, P, maps:get(region, P, <<"unknown">>))),
    Priority = to_integer(maps:get(<<"priority">>, P, maps:get(priority, P, 100)), 100),
    #{
        <<"id">> => Id,
        <<"region">> => Region,
        <<"endpoint">> => string:trim(Endpoint, trailing, "/"),
        <<"priority">> => Priority
    };
normalize_peer(Other) ->
    parse_peer_spec(to_binary(Other)).

constant_time_eq(A, B) when byte_size(A) =/= byte_size(B) ->
    false;
constant_time_eq(A, B) ->
    constant_time_xor(A, B, 0) =:= 0.

constant_time_xor(<<>>, <<>>, Acc) ->
    Acc;
constant_time_xor(<<X, RestA/binary>>, <<Y, RestB/binary>>, Acc) ->
    constant_time_xor(RestA, RestB, Acc bor (X bxor Y)).

sanitize_json(M) when is_map(M) ->
    maps:fold(
        fun(K, V, Acc) ->
            Acc#{to_binary(K) => sanitize_json(V)}
        end,
        #{},
        M
    );
sanitize_json(L) when is_list(L) ->
    [sanitize_json(Item) || Item <- L];
sanitize_json(true) -> true;
sanitize_json(false) -> false;
sanitize_json(null) -> null;
sanitize_json(undefined) -> null;
sanitize_json(A) when is_atom(A) -> atom_to_binary(A, utf8);
sanitize_json(B) when is_binary(B) -> B;
sanitize_json(N) when is_integer(N); is_float(N) -> N;
sanitize_json(Other) -> to_binary(Other).

normalize_binding_key(Key) ->
    string:lowercase(string:trim(to_binary(Key))).

normalize_bindings_cfg_map(Map) ->
    maps:fold(
        fun(K, V, Acc) ->
            KeyBin = normalize_binding_key(K),
            NormV = case V of
                M when is_map(M) ->
                    maps:fold(
                        fun(MK, MV, MAcc) -> MAcc#{to_binary(MK) => MV} end,
                        #{},
                        M
                    );
                Other ->
                    Other
            end,
            Acc#{KeyBin => NormV}
        end,
        #{},
        Map
    ).

parse_bool(true, _Default) -> true;
parse_bool(false, _Default) -> false;
parse_bool(B, Default) when is_binary(B) ->
    parse_bool(string:lowercase(string:trim(binary_to_list(B))), Default);
parse_bool(L, Default) when is_list(L) ->
    case string:lowercase(string:trim(L)) of
        "true" -> true;
        "1" -> true;
        "yes" -> true;
        "on" -> true;
        "false" -> false;
        "0" -> false;
        "no" -> false;
        "off" -> false;
        _ -> Default
    end;
parse_bool(1, _Default) -> true;
parse_bool(0, _Default) -> false;
parse_bool(_, Default) -> Default.
