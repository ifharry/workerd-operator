-module(workerd_rpc_hlc).

-export([
    zero/1,
    tick/2,
    receive_hlc/3,
    compare/2,
    normalize/2,
    to_map/1
]).

-type hlc() :: #{
    binary() => integer() | binary()
}.

-spec zero(binary()) -> hlc().
zero(PopId) ->
    #{
        <<"wall_ms">> => 0,
        <<"logical">> => 0,
        <<"pop_id">> => workerd_rpc_config:to_binary(PopId)
    }.

-spec tick(hlc(), binary()) -> hlc().
tick(Prev, PopId) ->
    PopBin = workerd_rpc_config:to_binary(PopId),
    Now = erlang:system_time(millisecond),
    #{<<"wall_ms">> := PrevWall, <<"logical">> := PrevLog} = normalize(Prev, PopBin),
    case Now > PrevWall of
        true ->
            #{<<"wall_ms">> => Now, <<"logical">> => 0, <<"pop_id">> => PopBin};
        false ->
            #{<<"wall_ms">> => PrevWall, <<"logical">> => PrevLog + 1, <<"pop_id">> => PopBin}
    end.

-spec receive_hlc(hlc(), hlc(), binary()) -> hlc().
receive_hlc(Local, Remote, PopId) ->
    PopBin = workerd_rpc_config:to_binary(PopId),
    Now = erlang:system_time(millisecond),
    #{<<"wall_ms">> := LWall, <<"logical">> := LLog} = normalize(Local, PopBin),
    #{<<"wall_ms">> := RWall, <<"logical">> := RLog} = normalize(Remote, PopBin),
    MaxWall = max(Now, max(LWall, RWall)),
    NewLog = if
        MaxWall =:= LWall andalso MaxWall =:= RWall ->
            max(LLog, RLog) + 1;
        MaxWall =:= LWall ->
            LLog + 1;
        MaxWall =:= RWall ->
            RLog + 1;
        true ->
            0
    end,
    #{<<"wall_ms">> => MaxWall, <<"logical">> => NewLog, <<"pop_id">> => PopBin}.

-spec compare(hlc(), hlc()) -> gt | lt | eq.
compare(A, B) ->
    #{<<"wall_ms">> := WA, <<"logical">> := LA, <<"pop_id">> := PA} = normalize(A, <<>>),
    #{<<"wall_ms">> := WB, <<"logical">> := LB, <<"pop_id">> := PB} = normalize(B, <<>>),
    KeyA = {WA, LA, PA},
    KeyB = {WB, LB, PB},
    if
        KeyA > KeyB -> gt;
        KeyA < KeyB -> lt;
        true -> eq
    end.

-spec normalize(term(), binary()) -> hlc().
normalize(#{<<"wall_ms">> := W, <<"logical">> := L, <<"pop_id">> := P}, _DefaultPop) ->
    #{
        <<"wall_ms">> => workerd_rpc_config:to_integer(W, 0),
        <<"logical">> => workerd_rpc_config:to_integer(L, 0),
        <<"pop_id">> => workerd_rpc_config:to_binary(P)
    };
normalize(#{<<"physical_ms">> := W} = M, DefaultPop) ->
    #{
        <<"wall_ms">> => workerd_rpc_config:to_integer(W, 0),
        <<"logical">> => workerd_rpc_config:to_integer(maps:get(<<"logical">>, M, 0), 0),
        <<"pop_id">> => workerd_rpc_config:to_binary(maps:get(<<"pop_id">>, M, DefaultPop))
    };
normalize(M, DefaultPop) when is_map(M) ->
    #{
        <<"wall_ms">> => workerd_rpc_config:to_integer(maps:get(<<"wall_ms">>, M, 0), 0),
        <<"logical">> => workerd_rpc_config:to_integer(maps:get(<<"logical">>, M, 0), 0),
        <<"pop_id">> => workerd_rpc_config:to_binary(maps:get(<<"pop_id">>, M, DefaultPop))
    };
normalize(_, DefaultPop) ->
    zero(DefaultPop).

to_map(Hlc) ->
    normalize(Hlc, <<>>).
