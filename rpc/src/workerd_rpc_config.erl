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
    otp_release/0,
    node_bin/0,
    record_start_time/0,
    uptime_ms/0,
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
    case auth_token() of
        <<>> ->
            ok;
        Expected ->
            case Provided of
                undefined ->
                    {error, unauthorized};
                Token when is_binary(Token) ->
                    case constant_time_eq(Token, Expected) of
                        true -> ok;
                        false -> {error, unauthorized}
                    end;
                Token when is_list(Token) ->
                    check_auth(list_to_binary(Token));
                _ ->
                    {error, unauthorized}
            end
    end.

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

%% Internal helpers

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
