-module(workerd_rpc_tcp).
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

-define(MAX_FRAME_BYTES, 16777216). %% 16 MiB per docs/PROTOCOL.md
-define(RECV_TIMEOUT_MS, 300000).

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
    Port = workerd_rpc_config:tcp_port(),
    Opts = [
        binary,
        {packet, 4},
        {packet_size, ?MAX_FRAME_BYTES},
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
            {stop, {tcp_listen_failed, Port, Reason}}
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
%%% Acceptor & Connection Handler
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
        {error, _Reason} ->
            timer:sleep(50),
            accept_loop(LSock)
    end.

conn_init(Sock) ->
    receive
        {socket_ready, Sock} ->
            conn_loop(Sock)
    after 5000 ->
        safe_close(Sock)
    end.

conn_loop(Sock) ->
    case gen_tcp:recv(Sock, 0, ?RECV_TIMEOUT_MS) of
        {ok, Frame} ->
            Resp = case workerd_rpc_config:json_decode(Frame) of
                {ok, ReqMap} when is_map(ReqMap) ->
                    workerd_rpc_dispatch:handle_request(ReqMap, undefined);
                {ok, _Other} ->
                    #{
                        <<"id">> => null,
                        <<"ok">> => false,
                        <<"error">> => #{
                            <<"code">> => <<"invalid_request">>,
                            <<"message">> => <<"JSON frame must be an object">>
                        }
                    };
                {error, _Reason} ->
                    #{
                        <<"id">> => null,
                        <<"ok">> => false,
                        <<"error">> => #{
                            <<"code">> => <<"invalid_json">>,
                            <<"message">> => <<"Failed to decode JSON frame">>
                        }
                    }
            end,
            RespBin = workerd_rpc_config:json_encode(Resp),
            case gen_tcp:send(Sock, RespBin) of
                ok ->
                    conn_loop(Sock);
                {error, _} ->
                    safe_close(Sock)
            end;
        {error, closed} ->
            ok;
        {error, timeout} ->
            safe_close(Sock);
        {error, _Reason} ->
            safe_close(Sock)
    end.

safe_close(Sock) ->
    try gen_tcp:close(Sock) catch _:_ -> ok end.
