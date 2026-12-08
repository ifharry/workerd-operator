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
        {ok, Req, RestBuf} ->
            case handle_http_request(Sock, Req) of
                sse_done ->
                    safe_close(Sock);
                {reply, Status, ExtraHeaders, Body} ->
                    KeepAlive = should_keep_alive(Req),
                    case send_http_response(Sock, Status, ExtraHeaders, Body, KeepAlive) of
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
%%% Routing & Handlers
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

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"cluster">>], _Query, _Headers, _Body, _Auth) ->
    Status = workerd_rpc_dispatch:cluster_status(),
    json_reply(200, Status#{<<"ok">> => true});

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"call">>], _Query, _Headers, Body, Auth) ->
    case workerd_rpc_config:json_decode(Body) of
        {ok, ReqMap} when is_map(ReqMap) ->
            Resp = workerd_rpc_dispatch:handle_request(ReqMap, Auth),
            json_reply(200, Resp);
        _ ->
            json_reply(400, #{
                <<"id">> => null,
                <<"ok">> => false,
                <<"error">> => #{<<"code">> => <<"invalid_json">>, <<"message">> => <<"Expected JSON object">>}
            })
    end;

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"binding">>, <<"invoke">>], _Query, Headers, Body, _Auth) ->
    case workerd_rpc_config:json_decode(Body) of
        {ok, Map0} when is_map(Map0) ->
            Params = enrich_binding_params(Map0, Headers),
            case workerd_rpc_bindings:invoke(Params) of
                {ok, Result} ->
                    json_reply(200, #{<<"ok">> => true, <<"result">> => Result});
                {error, Code, Msg} ->
                    json_reply(200, #{
                        <<"ok">> => false,
                        <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}
                    })
            end;
        _ ->
            json_reply(400, #{
                <<"ok">> => false,
                <<"error">> => #{<<"code">> => <<"invalid_json">>, <<"message">> => <<"Expected JSON object">>}
            })
    end;

%% --- Tail Ingestion & History & SSE ---

route_authenticated(_Sock, <<"POST">>, [<<"rpc">>, <<"v1">>, <<"tail">>], _Query, Headers, Body, _Auth) ->
    case workerd_rpc_config:json_decode(Body) of
        {ok, Map} when is_map(Map) ->
            Worker = maps:get(<<"worker">>, Map, maps:get(<<"x-worker-name">>, Headers, <<>>)),
            Ns = maps:get(<<"namespace">>, Map, <<"default">>),
            Events = normalize_events_list(maps:get(<<"events">>, Map, [])),
            case Worker of
                <<>> ->
                    json_reply(400, #{<<"ok">> => false, <<"error">> => #{<<"code">> => <<"invalid_params">>, <<"message">> => <<"worker is required">>}});
                _ ->
                    {ok, Accepted, Subs} = workerd_rpc_tail:publish(Worker, Ns, Events),
                    json_reply(200, #{<<"ok">> => true, <<"accepted">> => Accepted, <<"subscribers">> => Subs})
            end;
        _ ->
            json_reply(400, #{<<"ok">> => false, <<"error">> => #{<<"code">> => <<"invalid_json">>, <<"message">> => <<"Expected JSON object">>}})
    end;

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

%% --- KV Endpoints (path-namespaced & header-namespaced) ---

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"kv">>, Ns, <<"keys">>], Query, _Headers, _Body, _Auth) ->
    handle_kv_list(Ns, Query);

route_authenticated(_Sock, Method, [<<"rpc">>, <<"v1">>, <<"kv">>, Ns, <<"values">> | KeyParts], Query, _Headers, Body, _Auth)
    when KeyParts =/= []
->
    Key = join_segments(KeyParts),
    handle_kv_key(Method, Ns, Key, Query, Body);

route_authenticated(_Sock, <<"GET">>, [<<"rpc">>, <<"v1">>, <<"kv">>], Query, Headers, _Body, _Auth) ->
    Ns = kv_namespace_from_headers(Headers),
    handle_kv_list(Ns, Query);

route_authenticated(_Sock, Method, [<<"rpc">>, <<"v1">>, <<"kv">> | KeyParts], Query, Headers, Body, _Auth)
    when KeyParts =/= []
->
    Ns = kv_namespace_from_headers(Headers),
    Key = join_segments(KeyParts),
    handle_kv_key(Method, Ns, Key, Query, Body);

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
%%% KV, Queue & SSE Helpers
%%%===================================================================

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
    {ok, Accepted} = workerd_rpc_registry:queue_enqueue(QueueName, Msg),
    json_reply(200, #{<<"ok">> => true, <<"accepted">> => Accepted}).

handle_queue_batch(QueueName, Headers, Body) ->
    Messages = case workerd_rpc_config:json_decode(Body) of
        {ok, #{<<"messages">> := Msgs}} when is_list(Msgs) ->
            Msgs;
        {ok, Msgs} when is_list(Msgs) ->
            Msgs;
        _ ->
            [#{<<"format">> => maps:get(<<"x-msg-fmt">>, Headers, <<"raw">>), <<"payload">> => Body}]
    end,
    {ok, Accepted} = workerd_rpc_registry:queue_enqueue_batch(QueueName, Messages),
    json_reply(200, #{<<"ok">> => true, <<"accepted">> => Accepted}).

handle_queue_single_or_batch(QueueName, Headers, Body) ->
    case workerd_rpc_config:json_decode(Body) of
        {ok, #{<<"messages">> := Msgs}} when is_list(Msgs) ->
            {ok, Accepted} = workerd_rpc_registry:queue_enqueue_batch(QueueName, Msgs),
            json_reply(200, #{<<"ok">> => true, <<"accepted">> => Accepted});
        {ok, Msgs} when is_list(Msgs) ->
            {ok, Accepted} = workerd_rpc_registry:queue_enqueue_batch(QueueName, Msgs),
            json_reply(200, #{<<"ok">> => true, <<"accepted">> => Accepted});
        _ ->
            handle_queue_single(QueueName, Headers, Body)
    end.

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
                    %% Consume trailing CRLF (or optional trailers ending with CRLF)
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
        Status,
        [{<<"Content-Type">>, <<"application/json">>}],
        workerd_rpc_config:json_encode(Term),
        KeepAlive
    ).

send_http_response(Sock, Status, ExtraHeaders, Body, KeepAlive) ->
    ConnVal = case KeepAlive of
        true -> <<"keep-alive">>;
        false -> <<"close">>
    end,
    HeadersIolist = [
        [K, <<": ">>, V, <<"\r\n">>] || {K, V} <- ExtraHeaders
    ],
    Resp = [
        <<"HTTP/1.1 ">>, integer_to_binary(Status), <<" ">>, reason_phrase(Status), <<"\r\n">>,
        HeadersIolist,
        <<"Content-Length: ">>, integer_to_binary(byte_size(Body)), <<"\r\n">>,
        <<"Connection: ">>, ConnVal, <<"\r\n">>,
        <<"\r\n">>,
        Body
    ],
    gen_tcp:send(Sock, Resp).

reason_phrase(200) -> <<"OK">>;
reason_phrase(201) -> <<"Created">>;
reason_phrase(204) -> <<"No Content">>;
reason_phrase(400) -> <<"Bad Request">>;
reason_phrase(401) -> <<"Unauthorized">>;
reason_phrase(404) -> <<"Not Found">>;
reason_phrase(405) -> <<"Method Not Allowed">>;
reason_phrase(413) -> <<"Payload Too Large">>;
reason_phrase(500) -> <<"Internal Server Error">>;
reason_phrase(_) -> <<"OK">>.

%%%===================================================================
%%% Miscellaneous Helpers
%%%===================================================================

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
