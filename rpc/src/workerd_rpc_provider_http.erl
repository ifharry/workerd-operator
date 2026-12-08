-module(workerd_rpc_provider_http).
-behaviour(workerd_rpc_binding).

-export([invoke/4]).

invoke(Method, Args, Config, Meta) ->
    Provider = maps:get(provider, Meta, #{}),
    Endpoint = workerd_rpc_config:to_binary(
        maps:get(<<"endpoint">>, Config, maps:get(<<"endpoint">>, Provider, <<>>))
    ),
    case Endpoint of
        <<>> ->
            {error, <<"invalid_config">>, <<"http_service provider requires an endpoint URL">>};
        _ ->
            Mode = workerd_rpc_config:to_binary(maps:get(<<"mode">>, Config, <<>>)),
            IsRawMethod = lists:member(
                string:lowercase(Method),
                [<<"get">>, <<"post">>, <<"put">>, <<"delete">>, <<"patch">>, <<"head">>, <<"request">>]
            ),
            case Mode =:= <<"raw">> orelse IsRawMethod of
                true ->
                    invoke_raw(string:lowercase(Method), Args, Endpoint, Config, Provider);
                false ->
                    invoke_rpc(Method, Args, Endpoint, Config, Meta, Provider)
            end
    end.

%%%===================================================================
%%% Raw HTTP forwarding mode
%%%===================================================================

invoke_raw(<<"request">>, [Spec], Endpoint, Config, Provider) when is_map(Spec) ->
    HttpMethod = string:lowercase(workerd_rpc_config:to_binary(maps:get(<<"method">>, Spec, <<"get">>))),
    Path = workerd_rpc_config:to_binary(maps:get(<<"path">>, Spec, <<>>)),
    ExtraHeaders = workerd_rpc_config:ensure_map(maps:get(<<"headers">>, Spec, #{})),
    Body = maps:get(<<"body">>, Spec, undefined),
    do_raw_http(HttpMethod, join_url(Endpoint, Path), ExtraHeaders, Body, Config, Provider);

invoke_raw(<<"request">>, [HttpMethod, Path], Endpoint, Config, Provider) ->
    do_raw_http(
        string:lowercase(workerd_rpc_config:to_binary(HttpMethod)),
        join_url(Endpoint, workerd_rpc_config:to_binary(Path)),
        #{},
        undefined,
        Config,
        Provider
    );

invoke_raw(<<"request">>, [HttpMethod, Path, Opts], Endpoint, Config, Provider) when is_map(Opts) ->
    ExtraHeaders = workerd_rpc_config:ensure_map(maps:get(<<"headers">>, Opts, #{})),
    Body = maps:get(<<"body">>, Opts, undefined),
    do_raw_http(
        string:lowercase(workerd_rpc_config:to_binary(HttpMethod)),
        join_url(Endpoint, workerd_rpc_config:to_binary(Path)),
        ExtraHeaders,
        Body,
        Config,
        Provider
    );

invoke_raw(Method, Args, Endpoint, Config, Provider) when
    Method =:= <<"get">>; Method =:= <<"delete">>; Method =:= <<"head">>
->
    {Path, ExtraHeaders} = case Args of
        [] -> {<<>>, #{}};
        [P] -> {workerd_rpc_config:to_binary(P), #{}};
        [P, Opts] when is_map(Opts) ->
            {workerd_rpc_config:to_binary(P), workerd_rpc_config:ensure_map(maps:get(<<"headers">>, Opts, #{}))};
        _ -> {<<>>, #{}}
    end,
    do_raw_http(Method, join_url(Endpoint, Path), ExtraHeaders, undefined, Config, Provider);

invoke_raw(Method, Args, Endpoint, Config, Provider) when
    Method =:= <<"post">>; Method =:= <<"put">>; Method =:= <<"patch">>
->
    {Path, Body, ExtraHeaders} = case Args of
        [] -> {<<>>, <<>>, #{}};
        [P] -> {workerd_rpc_config:to_binary(P), <<>>, #{}};
        [P, B] -> {workerd_rpc_config:to_binary(P), B, #{}};
        [P, B, Opts] when is_map(Opts) ->
            {workerd_rpc_config:to_binary(P), B, workerd_rpc_config:ensure_map(maps:get(<<"headers">>, Opts, #{}))};
        _ -> {<<>>, <<>>, #{}}
    end,
    do_raw_http(Method, join_url(Endpoint, Path), ExtraHeaders, Body, Config, Provider);

invoke_raw(Method, _Args, _Endpoint, _Config, _Provider) ->
    {error, <<"unknown_method">>, <<"Unsupported raw HTTP method: ", Method/binary>>}.

do_raw_http(HttpMethodBin, Url, ExtraHeaders, Body, Config, Provider) ->
    HttpMethod = to_httpc_method(HttpMethodBin),
    Headers = build_headers(Provider, Config, ExtraHeaders),
    TimeoutMs = max(200, workerd_rpc_config:to_integer(maps:get(<<"timeout_ms">>, Provider, 5000), 5000)),
    Req = case HttpMethod of
        M when M =:= get; M =:= delete; M =:= head ->
            {binary_to_list(Url), Headers};
        _ ->
            {ContentType, BodyBin} = encode_http_body(Body, Headers),
            {binary_to_list(Url), Headers, ContentType, BodyBin}
    end,
    HttpOpts = [{timeout, TimeoutMs}, {connect_timeout, min(TimeoutMs, 3000)}],
    case httpc:request(HttpMethod, Req, HttpOpts, [{body_format, binary}]) of
        {ok, {{_Vsn, Status, _Reason}, RespHeaders, RespBody}} ->
            HeadersMap = lists:foldl(
                fun({K, V}, Acc) ->
                    Acc#{string:lowercase(workerd_rpc_config:to_binary(K)) => workerd_rpc_config:to_binary(V)}
                end,
                #{},
                RespHeaders
            ),
            {ok, #{
                <<"status">> => Status,
                <<"headers">> => HeadersMap,
                <<"body">> => RespBody
            }};
        {error, Reason} ->
            Msg = iolist_to_binary(io_lib:format("HTTP request to ~s failed: ~p", [Url, Reason])),
            {error, <<"http_request_error">>, Msg}
    end.

%%%===================================================================
%%% Default JSON RPC forwarding mode
%%%===================================================================

invoke_rpc(Method, Args, Endpoint, Config, Meta, Provider) ->
    Payload = workerd_rpc_config:json_encode(#{
        <<"worker">> => maps:get(worker, Meta, <<"unknown">>),
        <<"namespace">> => maps:get(namespace, Meta, <<"default">>),
        <<"binding_type">> => maps:get(binding_type, Meta, <<>>),
        <<"binding_name">> => maps:get(binding_name, Meta, <<>>),
        <<"config">> => Config,
        <<"method">> => Method,
        <<"args">> => Args
    }),
    Headers = build_headers(Provider, Config, #{}),
    TimeoutMs = max(200, workerd_rpc_config:to_integer(maps:get(<<"timeout_ms">>, Provider, 5000), 5000)),
    Req = {binary_to_list(Endpoint), Headers, "application/json", Payload},
    HttpOpts = [{timeout, TimeoutMs}, {connect_timeout, min(TimeoutMs, 3000)}],
    case httpc:request(post, Req, HttpOpts, [{body_format, binary}]) of
        {ok, {{_Vsn, Status, _Reason}, _RespHeaders, RespBody}} when Status >= 200, Status < 300 ->
            case workerd_rpc_config:json_decode(RespBody) of
                {ok, #{<<"ok">> := true} = Env} ->
                    {ok, maps:get(<<"result">>, Env, null)};
                {ok, #{<<"ok">> := false} = Env} ->
                    ErrObj = workerd_rpc_config:ensure_map(maps:get(<<"error">>, Env, #{})),
                    Code = workerd_rpc_config:to_binary(maps:get(<<"code">>, ErrObj, <<"remote_error">>)),
                    Msg = workerd_rpc_config:to_binary(maps:get(<<"message">>, ErrObj, <<"Remote binding error">>)),
                    {error, Code, Msg};
                {ok, DirectJson} ->
                    {ok, DirectJson};
                {error, _} ->
                    {ok, RespBody}
            end;
        {ok, {{_Vsn, Status, _Reason}, _RespHeaders, RespBody}} ->
            Msg = iolist_to_binary(io_lib:format("HTTP ~p from ~s: ~s", [Status, Endpoint, RespBody])),
            {error, <<"http_status_error">>, Msg};
        {error, Reason} ->
            Msg = iolist_to_binary(io_lib:format("HTTP RPC to ~s failed: ~p", [Endpoint, Reason])),
            {error, <<"http_request_error">>, Msg}
    end.

%%%===================================================================
%%% Helpers
%%%===================================================================

build_headers(Provider, Config, ExtraHeaders) ->
    H1 = workerd_rpc_config:ensure_map(maps:get(<<"headers">>, Provider, #{})),
    H2 = workerd_rpc_config:ensure_map(maps:get(<<"headers">>, Config, #{})),
    Merged0 = maps:merge(maps:merge(H1, H2), ExtraHeaders),
    Secret = maps:get(<<"secret">>, Provider, <<>>),
    HasAuth = lists:any(
        fun(K) -> string:lowercase(workerd_rpc_config:to_binary(K)) =:= <<"authorization">> end,
        maps:keys(Merged0)
    ),
    Merged = case Secret =/= <<>> andalso not HasAuth of
        true -> Merged0#{<<"Authorization">> => <<"Bearer ", Secret/binary>>};
        false -> Merged0
    end,
    [{binary_to_list(workerd_rpc_config:to_binary(K)), binary_to_list(workerd_rpc_config:to_binary(V))}
     || {K, V} <- maps:to_list(Merged)].

encode_http_body(undefined, _Headers) ->
    {"text/plain", <<>>};
encode_http_body(Body, Headers) when is_binary(Body) ->
    {find_content_type(Headers, "text/plain"), Body};
encode_http_body(Body, Headers) when is_map(Body); is_list(Body) ->
    {find_content_type(Headers, "application/json"), workerd_rpc_config:json_encode(Body)};
encode_http_body(Body, Headers) ->
    {find_content_type(Headers, "text/plain"), workerd_rpc_config:to_binary(Body)}.

find_content_type([], Default) ->
    Default;
find_content_type([{K, V} | Rest], Default) ->
    case string:lowercase(K) of
        "content-type" -> V;
        _ -> find_content_type(Rest, Default)
    end.

join_url(Base, <<>>) ->
    Base;
join_url(Base, Path) ->
    case binary:match(Path, [<<"http://">>, <<"https://">>]) of
        {0, _} ->
            Path;
        _ ->
            BaseTrim = string:trim(Base, trailing, "/"),
            PathClean = case Path of
                <<"/", _/binary>> -> Path;
                <<"?", _/binary>> -> Path;
                _ -> <<"/", Path/binary>>
            end,
            <<BaseTrim/binary, PathClean/binary>>
    end.

to_httpc_method(<<"get">>) -> get;
to_httpc_method(<<"post">>) -> post;
to_httpc_method(<<"put">>) -> put;
to_httpc_method(<<"delete">>) -> delete;
to_httpc_method(<<"patch">>) -> patch;
to_httpc_method(<<"head">>) -> head;
to_httpc_method(_) -> get.
