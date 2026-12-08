-module(workerd_rpc_provider_redis).
-behaviour(workerd_rpc_binding).

-export([
    invoke/4,
    encode_resp/1,
    parse_endpoint/1,
    exec_command/2
]).

exec_command(Endpoint, CmdParts) when is_binary(Endpoint), is_list(CmdParts) ->
    case parse_endpoint(Endpoint) of
        {error, Reason} ->
            {error, <<"invalid_endpoint">>, Reason};
        {ok, #{host := Host, port := Port, password := UrlPass, db := Db}} ->
            run_tcp_command(Host, Port, UrlPass, Db, CmdParts, 3000)
    end.

invoke(Method, Args, Config, Meta) ->
    Provider = maps:get(provider, Meta, #{}),
    Endpoint = workerd_rpc_config:to_binary(
        maps:get(<<"endpoint">>, Config, maps:get(<<"endpoint">>, Provider, <<>>))
    ),
    Mode = workerd_rpc_config:to_binary(maps:get(<<"mode">>, Config, <<>>)),
    case Mode =:= <<"memory">> orelse Endpoint =:= <<>> orelse Endpoint =:= <<"memory://">> of
        true ->
            invoke_memory(Method, Args, Config, Meta);
        false ->
            invoke_tcp(Method, Args, Config, Meta, Endpoint, Provider)
    end.

%%%===================================================================
%%% In-memory ETS fallback mode
%%%===================================================================

invoke_memory(Method, Args, Config, Meta) ->
    Ns = memory_ns(Config, Meta),
    case Method of
        <<"get">> ->
            case Args of
                [Key] ->
                    case workerd_rpc_registry:kv_get(Ns, Key) of
                        {ok, Val} -> {ok, Val};
                        {error, not_found} -> {ok, null}
                    end;
                _ ->
                    {error, <<"invalid_args">>, <<"get(key) requires 1 argument">>}
            end;
        <<"set">> ->
            case Args of
                [Key, Val] ->
                    ok = workerd_rpc_registry:kv_put(Ns, Key, Val, #{}),
                    {ok, <<"OK">>};
                [Key, Val, TtlSec] ->
                    ok = workerd_rpc_registry:kv_put(Ns, Key, Val, #{<<"ttl">> => TtlSec}),
                    {ok, <<"OK">>};
                _ ->
                    {error, <<"invalid_args">>, <<"set(key, value, ttlSec?) requires 2 or 3 arguments">>}
            end;
        <<"del">> ->
            case Args of
                [] ->
                    {error, <<"invalid_args">>, <<"del(key, ...) requires at least 1 argument">>};
                Keys ->
                    Deleted = lists:foldl(
                        fun(K, Acc) ->
                            case workerd_rpc_registry:kv_get(Ns, K) of
                                {ok, _} ->
                                    ok = workerd_rpc_registry:kv_delete(Ns, K),
                                    Acc + 1;
                                {error, not_found} ->
                                    Acc
                            end
                        end,
                        0,
                        Keys
                    ),
                    {ok, Deleted}
            end;
        <<"incr">> ->
            case Args of
                [Key] ->
                    {ok, NewVal} = workerd_rpc_registry:kv_incr(Ns, Key, 1),
                    {ok, NewVal};
                _ ->
                    {error, <<"invalid_args">>, <<"incr(key) requires 1 argument">>}
            end;
        <<"expire">> ->
            case Args of
                [Key, TtlSec] ->
                    case workerd_rpc_registry:kv_get(Ns, Key) of
                        {ok, Val} ->
                            ok = workerd_rpc_registry:kv_put(Ns, Key, Val, #{<<"ttl">> => TtlSec}),
                            {ok, 1};
                        {error, not_found} ->
                            {ok, 0}
                    end;
                _ ->
                    {error, <<"invalid_args">>, <<"expire(key, ttlSec) requires 2 arguments">>}
            end;
        <<"cmd">> ->
            case Args of
                [Cmd | Rest] ->
                    CmdLower = string:lowercase(workerd_rpc_config:to_binary(Cmd)),
                    case CmdLower of
                        <<"ping">> -> {ok, <<"PONG">>};
                        _ -> invoke_memory(CmdLower, Rest, Config, Meta)
                    end;
                _ ->
                    {error, <<"invalid_args">>, <<"cmd(command, ...args) requires a command">>}
            end;
        _ ->
            {error, <<"unknown_method">>, <<"redis provider has no method: ", Method/binary>>}
    end.

memory_ns(Config, Meta) ->
    Ns = maps:get(namespace, Meta, <<"default">>),
    BindingName = maps:get(binding_name, Meta, <<"redis">>),
    Scope = case maps:get(<<"prefix">>, Config, undefined) of
        undefined -> BindingName;
        <<>> -> BindingName;
        P -> workerd_rpc_config:to_binary(P)
    end,
    <<Ns/binary, ":redis_mem:", Scope/binary>>.

%%%===================================================================
%%% Real RESP2 TCP client over gen_tcp
%%%===================================================================

invoke_tcp(Method, Args, Config, _Meta, Endpoint, Provider) ->
    Prefix = workerd_rpc_config:to_binary(maps:get(<<"prefix">>, Config, <<>>)),
    case build_command(Method, Args, Prefix) of
        {error, Code, Msg} ->
            {error, Code, Msg};
        {ok, CmdParts} ->
            TimeoutMs = max(200, workerd_rpc_config:to_integer(maps:get(<<"timeout_ms">>, Provider, 5000), 5000)),
            case parse_endpoint(Endpoint) of
                {error, Reason} ->
                    {error, <<"invalid_endpoint">>, Reason};
                {ok, #{host := Host, port := Port, password := UrlPass, db := Db}} ->
                    Secret = maps:get(<<"secret">>, Provider, <<>>),
                    Password = case UrlPass of
                        <<>> -> Secret;
                        _ -> UrlPass
                    end,
                    run_tcp_command(Host, Port, Password, Db, CmdParts, TimeoutMs)
            end
    end.

build_command(<<"get">>, [Key], Prefix) ->
    {ok, [<<"GET">>, apply_prefix(Prefix, Key)]};
build_command(<<"get">>, _, _) ->
    {error, <<"invalid_args">>, <<"get(key) requires 1 argument">>};

build_command(<<"set">>, [Key, Val], Prefix) ->
    {ok, [<<"SET">>, apply_prefix(Prefix, Key), encode_val(Val)]};
build_command(<<"set">>, [Key, Val, TtlSec], Prefix) ->
    {ok, [<<"SET">>, apply_prefix(Prefix, Key), encode_val(Val), <<"EX">>, workerd_rpc_config:to_binary(TtlSec)]};
build_command(<<"set">>, _, _) ->
    {error, <<"invalid_args">>, <<"set(key, value, ttlSec?) requires 2 or 3 arguments">>};

build_command(<<"del">>, Keys, Prefix) when is_list(Keys), Keys =/= [] ->
    {ok, [<<"DEL">> | [apply_prefix(Prefix, K) || K <- Keys]]};
build_command(<<"del">>, _, _) ->
    {error, <<"invalid_args">>, <<"del(key, ...) requires at least 1 argument">>};

build_command(<<"incr">>, [Key], Prefix) ->
    {ok, [<<"INCR">>, apply_prefix(Prefix, Key)]};
build_command(<<"incr">>, _, _) ->
    {error, <<"invalid_args">>, <<"incr(key) requires 1 argument">>};

build_command(<<"expire">>, [Key, TtlSec], Prefix) ->
    {ok, [<<"EXPIRE">>, apply_prefix(Prefix, Key), workerd_rpc_config:to_binary(TtlSec)]};
build_command(<<"expire">>, _, _) ->
    {error, <<"invalid_args">>, <<"expire(key, ttlSec) requires 2 arguments">>};

build_command(<<"cmd">>, [Cmd | Rest], _Prefix) ->
    {ok, [workerd_rpc_config:to_binary(Cmd) | [encode_val(A) || A <- Rest]]};
build_command(<<"cmd">>, _, _) ->
    {error, <<"invalid_args">>, <<"cmd(command, ...args) requires a command">>};

build_command(Method, _, _) ->
    {error, <<"unknown_method">>, <<"redis provider has no method: ", Method/binary>>}.

apply_prefix(<<>>, Key) ->
    workerd_rpc_config:to_binary(Key);
apply_prefix(Prefix, Key) ->
    K = workerd_rpc_config:to_binary(Key),
    <<Prefix/binary, K/binary>>.

encode_val(V) when is_binary(V) -> V;
encode_val(V) when is_integer(V) -> integer_to_binary(V);
encode_val(V) when is_float(V) -> float_to_binary(V, [short]);
encode_val(V) when is_boolean(V) -> atom_to_binary(V, utf8);
encode_val(null) -> <<>>;
encode_val(V) -> workerd_rpc_config:json_encode(V).

run_tcp_command(Host, Port, Password, Db, CmdParts, TimeoutMs) ->
    Opts = [binary, {packet, raw}, {active, false}, {nodelay, true}],
    case gen_tcp:connect(Host, Port, Opts, TimeoutMs) of
        {error, Reason} ->
            Msg = iolist_to_binary(io_lib:format("Redis connect failed (~s:~p): ~p", [Host, Port, Reason])),
            {error, <<"redis_connect_error">>, Msg};
        {ok, Sock} ->
            try
                case maybe_auth(Sock, Password, TimeoutMs) of
                    ok ->
                        case maybe_select(Sock, Db, TimeoutMs) of
                            ok ->
                                send_and_recv(Sock, CmdParts, TimeoutMs);
                            Err ->
                                Err
                        end;
                    Err ->
                        Err
                end
            after
                try gen_tcp:close(Sock) catch _:_ -> ok end
            end
    end.

maybe_auth(_Sock, <<>>, _TimeoutMs) ->
    ok;
maybe_auth(Sock, Password, TimeoutMs) ->
    case send_and_recv(Sock, [<<"AUTH">>, Password], TimeoutMs) of
        {ok, _} -> ok;
        Err -> Err
    end.

maybe_select(_Sock, undefined, _TimeoutMs) ->
    ok;
maybe_select(_Sock, 0, _TimeoutMs) ->
    ok;
maybe_select(Sock, Db, TimeoutMs) when is_integer(Db), Db > 0 ->
    case send_and_recv(Sock, [<<"SELECT">>, integer_to_binary(Db)], TimeoutMs) of
        {ok, _} -> ok;
        Err -> Err
    end.

send_and_recv(Sock, CmdParts, TimeoutMs) ->
    Payload = encode_resp(CmdParts),
    case gen_tcp:send(Sock, Payload) of
        ok ->
            case recv_resp(Sock, <<>>, TimeoutMs) of
                {ok, {redis_error, ErrMsg}, _Rest} ->
                    {error, <<"redis_error">>, ErrMsg};
                {ok, Val, _Rest} ->
                    {ok, Val};
                {error, Reason} ->
                    Msg = iolist_to_binary(io_lib:format("Redis recv failed: ~p", [Reason])),
                    {error, <<"redis_io_error">>, Msg}
            end;
        {error, Reason} ->
            Msg = iolist_to_binary(io_lib:format("Redis send failed: ~p", [Reason])),
            {error, <<"redis_io_error">>, Msg}
    end.

%%%===================================================================
%%% RESP2 Wire Encoder & Decoder
%%%===================================================================

encode_resp(Parts) when is_list(Parts) ->
    Count = integer_to_binary(length(Parts)),
    Body = [encode_bulk(workerd_rpc_config:to_binary(P)) || P <- Parts],
    iolist_to_binary([<<"*">>, Count, <<"\r\n">>, Body]).

encode_bulk(Bin) when is_binary(Bin) ->
    Len = integer_to_binary(byte_size(Bin)),
    [<<"$">>, Len, <<"\r\n">>, Bin, <<"\r\n">>].

recv_resp(Sock, Buf, TimeoutMs) ->
    case read_line(Sock, Buf, TimeoutMs) of
        {error, Reason} ->
            {error, Reason};
        {ok, <<"+", Simple/binary>>, Rest} ->
            {ok, Simple, Rest};
        {ok, <<"-", ErrMsg/binary>>, Rest} ->
            {ok, {redis_error, ErrMsg}, Rest};
        {ok, <<":", IntBin/binary>>, Rest} ->
            {ok, binary_to_integer(string:trim(IntBin)), Rest};
        {ok, <<"$", LenBin/binary>>, Rest} ->
            Len = binary_to_integer(string:trim(LenBin)),
            case Len < 0 of
                true ->
                    {ok, null, Rest};
                false ->
                    case read_exact(Sock, Rest, Len + 2, TimeoutMs) of
                        {ok, <<Data:Len/binary, "\r\n", More/binary>>} ->
                            {ok, Data, More};
                        {ok, <<Data:Len/binary, More/binary>>} ->
                            {ok, Data, More};
                        {error, Reason} ->
                            {error, Reason}
                    end
            end;
        {ok, <<"*", CountBin/binary>>, Rest} ->
            Count = binary_to_integer(string:trim(CountBin)),
            case Count < 0 of
                true ->
                    {ok, null, Rest};
                false ->
                    read_array(Sock, Rest, Count, [], TimeoutMs)
            end;
        {ok, Other, _Rest} ->
            {error, {unexpected_resp_line, Other}}
    end.

read_array(_Sock, Buf, 0, Acc, _TimeoutMs) ->
    {ok, lists:reverse(Acc), Buf};
read_array(Sock, Buf, N, Acc, TimeoutMs) ->
    case recv_resp(Sock, Buf, TimeoutMs) of
        {ok, Item, Rest} ->
            read_array(Sock, Rest, N - 1, [Item | Acc], TimeoutMs);
        {error, Reason} ->
            {error, Reason}
    end.

read_line(Sock, Buf, TimeoutMs) ->
    case binary:split(Buf, <<"\r\n">>) of
        [Line, Rest] ->
            {ok, Line, Rest};
        [_Incomplete] ->
            case gen_tcp:recv(Sock, 0, TimeoutMs) of
                {ok, Chunk} ->
                    read_line(Sock, <<Buf/binary, Chunk/binary>>, TimeoutMs);
                {error, Reason} ->
                    {error, Reason}
            end
    end.

read_exact(_Sock, Buf, Needed, _TimeoutMs) when byte_size(Buf) >= Needed ->
    {ok, Buf};
read_exact(Sock, Buf, Needed, TimeoutMs) ->
    case gen_tcp:recv(Sock, 0, TimeoutMs) of
        {ok, Chunk} ->
            read_exact(Sock, <<Buf/binary, Chunk/binary>>, Needed, TimeoutMs);
        {error, Reason} ->
            {error, Reason}
    end.

%%%===================================================================
%%% Endpoint URI Parser (redis://[user:pass@]host[:port][/db] or host:port)
%%%===================================================================

parse_endpoint(EndpointBin) when is_binary(EndpointBin) ->
    Str = string:trim(binary_to_list(EndpointBin)),
    Normalized = case lists:prefix("redis://", Str) orelse lists:prefix("rediss://", Str) of
        true -> Str;
        false -> "redis://" ++ Str
    end,
    case uri_string:parse(Normalized) of
        #{host := Host} = Parsed when Host =/= "" ->
            Port = maps:get(port, Parsed, 6379),
            Password = extract_password(maps:get(userinfo, Parsed, "")),
            Db = extract_db(maps:get(path, Parsed, "")),
            {ok, #{host => Host, port => Port, password => Password, db => Db}};
        _ ->
            {error, <<"Invalid Redis endpoint: ", EndpointBin/binary>>}
    end.

extract_password("") ->
    <<>>;
extract_password(UserInfo) ->
    case string:split(UserInfo, ":") of
        [_User, Pass] -> list_to_binary(Pass);
        [Pass] -> list_to_binary(Pass)
    end.

extract_db("") ->
    undefined;
extract_db("/") ->
    undefined;
extract_db("/" ++ Rest) ->
    workerd_rpc_config:to_integer(Rest, undefined);
extract_db(_) ->
    undefined.
