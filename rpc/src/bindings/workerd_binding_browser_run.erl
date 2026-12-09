-module(workerd_binding_browser_run).
-behaviour(workerd_native_binding).

%% Cloudflare Browser Rendering / Browser Run (`browser_run`, `[browser]`, type: `browser`)
%% Real downstream connector for Browserless, Playwright, Browser-Use, and Chrome CDP services.
%%
%% Configuration precedence:
%%   1. Environment variables:
%%        BINDING_BROWSER_RUN_ENDPOINT  (required; e.g. http://browserless.tools.svc:3000)
%%        BINDING_BROWSER_RUN_TOKEN     (optional auth token; Bearer header + Browserless query token)
%%        BINDING_BROWSER_RUN_PROVIDER  (optional; browserless | playwright | browser-use | cdp)
%%        BINDING_BROWSER_RUN_TIMEOUT_MS (optional; default 30000)
%%   2. BINDINGS_CONFIG_JSON["browser_run"] / application env `bindings_config`
%%        { "endpoint": "...", "token": "...", "provider": "browserless", "timeout_ms": 30000 }
%%
%% Returns `{error, <<"downstream_not_configured">>, Hint}` (HTTP 412) whenever no downstream
%% endpoint is configured.

-export([
    info/0,
    init/1,
    handle_rpc/3,
    handle_http/5,
    stats/0
]).

-define(STATS_TAB, workerd_binding_browser_run_stats).
-define(DEFAULT_PROVIDER, <<"browserless">>).
-define(DEFAULT_TIMEOUT_MS, 30000).
-define(DOWNSTREAM_HINT,
    <<"Browser Run downstream service is not configured. Set Helm values "
      "bindings.browser_run.enabled=true and bindings.browser_run.endpoint "
      "(with optional bindings.browser_run.provider and bindings.browser_run.tokenSecretRef), "
      "or set environment variable BINDING_BROWSER_RUN_ENDPOINT (and optional BINDING_BROWSER_RUN_TOKEN).">>).

-define(QUICK_ACTIONS, [
    <<"screenshot">>,
    <<"pdf">>,
    <<"content">>,
    <<"scrape">>,
    <<"markdown">>,
    <<"json">>,
    <<"links">>
]).

%%%===================================================================
%%% workerd_native_binding callbacks
%%%===================================================================

info() ->
    #{
        key => <<"browser_run">>,
        name => <<"Browser Run">>,
        wrangler_types => [<<"browser">>],
        category => <<"Compute & Browser">>,
        description => <<"Headless browser automation (screenshot, PDF, content, markdown, json, scrape, links, sessions, and CDP fetch) backed by a downstream browser service">>,
        toml_block => <<"[browser]">>,
        docs_url => <<"https://developers.cloudflare.com/browser-run/">>,
        default_enabled => true,
        backend => <<"http_downstream">>,
        requires_downstream => true,
        downstream_configured => is_downstream_configured(#{}),
        downstream_provider => current_provider(#{}),
        downstream_hint => ?DOWNSTREAM_HINT,
        methods => [
            <<"quick_action">>,
            <<"screenshot">>,
            <<"pdf">>,
            <<"content">>,
            <<"scrape">>,
            <<"markdown">>,
            <<"json">>,
            <<"links">>,
            <<"fetch">>,
            <<"acquire_session">>,
            <<"sessions">>,
            <<"limits">>
        ]
    }.

init(_Config) ->
    ensure_stats_table(),
    ok.

stats() ->
    #{
        <<"resource_count">> => stat_value(sessions_acquired),
        <<"requests">> => stat_value(requests),
        <<"errors">> => stat_value(errors),
        <<"requires_downstream">> => true,
        <<"downstream_configured">> => is_downstream_configured(#{}),
        <<"downstream_provider">> => current_provider(#{}),
        <<"downstream_hint">> => ?DOWNSTREAM_HINT
    }.

handle_rpc(<<"quick_action">>, Payload, Meta) ->
    Action = normalize_action(maps:get(<<"action">>, Payload, <<>>)),
    Options = case maps:get(<<"options">>, Payload, undefined) of
        M when is_map(M) -> M;
        _ -> maps:without([<<"action">>], Payload)
    end,
    do_quick_action(Action, Options, Meta);

handle_rpc(<<"screenshot">>, Payload, Meta) ->
    do_quick_action(<<"screenshot">>, Payload, Meta);
handle_rpc(<<"pdf">>, Payload, Meta) ->
    do_quick_action(<<"pdf">>, Payload, Meta);
handle_rpc(<<"content">>, Payload, Meta) ->
    do_quick_action(<<"content">>, Payload, Meta);
handle_rpc(<<"scrape">>, Payload, Meta) ->
    do_quick_action(<<"scrape">>, Payload, Meta);
handle_rpc(<<"markdown">>, Payload, Meta) ->
    do_quick_action(<<"markdown">>, Payload, Meta);
handle_rpc(<<"json">>, Payload, Meta) ->
    do_quick_action(<<"json">>, Payload, Meta);
handle_rpc(<<"links">>, Payload, Meta) ->
    do_quick_action(<<"links">>, Payload, Meta);

handle_rpc(<<"fetch">>, Payload, Meta) ->
    do_fetch(Payload, Meta);

handle_rpc(<<"acquire_session">>, Payload, Meta) ->
    do_acquire_session(Payload, Meta);

handle_rpc(<<"sessions">>, Payload, Meta) ->
    do_sessions(Payload, Meta);

handle_rpc(<<"limits">>, Payload, Meta) ->
    do_limits(Payload, Meta);

handle_rpc(Op, _Payload, _Meta) ->
    {error, <<"unsupported_op">>, <<"Unsupported browser_run operation: ", Op/binary>>}.

handle_http(<<"GET">>, [<<"sessions">>], _Headers, _Body, Meta) ->
    rpc_to_http(handle_rpc(<<"sessions">>, #{}, Meta));
handle_http(<<"GET">>, [<<"limits">>], _Headers, _Body, Meta) ->
    rpc_to_http(handle_rpc(<<"limits">>, #{}, Meta));
handle_http(Method, [<<"fetch">> | Rest], Headers, Body, Meta) ->
    case resolve_config(Meta) of
        {error, Code, Msg} ->
            http_error_reply(412, Code, Msg);
        {ok, Cfg} ->
            Path = case Rest of
                [] -> <<"/">>;
                _ -> <<"/", (iolist_to_binary(lists:join(<<"/">>, Rest)))/binary>>
            end,
            QueryStr = encode_query_map(maps:get(<<"query">>, Meta, #{})),
            inc_stat(requests),
            case proxy_http(Cfg, Method, Path, QueryStr, Headers, Body) of
                {ok, Status, RespHdrs, RespBody} ->
                    OutHdrs = [{K, V} || {K, V} <- maps:to_list(RespHdrs),
                                         K =/= <<"transfer-encoding">>,
                                         K =/= <<"content-length">>],
                    {reply, Status, OutHdrs, RespBody};
                {error, Code, Msg} ->
                    inc_stat(errors),
                    http_error_reply(502, Code, Msg)
            end
    end;
handle_http(_Method, _SubPath, _Headers, _Body, _Meta) ->
    http_error_reply(
        405,
        <<"method_not_allowed">>,
        <<"Use POST /rpc/v1/native/browser_run/:op, GET /sessions, GET /limits, or /fetch/*">>
    ).

%%%===================================================================
%%% Core Operations
%%%===================================================================

do_quick_action(Action, Options, Meta) ->
    case lists:member(Action, ?QUICK_ACTIONS) of
        false ->
            {error, <<"invalid_action">>,
             <<"Unsupported browser_run quickAction '", Action/binary,
               "'. Expected one of: screenshot, pdf, content, scrape, markdown, json, links">>};
        true ->
            with_downstream(Meta, fun(Cfg) ->
                Path = quick_action_path(maps:get(provider, Cfg), Action),
                CleanOpts = strip_internal_keys(workerd_rpc_config:ensure_map(Options)),
                ReqBody = workerd_rpc_config:json_encode(CleanOpts),
                ReqHeaders = #{
                    <<"content-type">> => <<"application/json">>,
                    <<"accept">> => <<"*/*">>
                },
                case proxy_http(Cfg, <<"POST">>, Path, <<>>, ReqHeaders, ReqBody) of
                    {ok, Status, RespHdrs, RespBody} when Status >= 200, Status < 300 ->
                        {ok, format_quick_action_response(Action, Status, RespHdrs, RespBody, Cfg)};
                    {ok, Status, _RespHdrs, RespBody} ->
                        inc_stat(errors),
                        Msg = iolist_to_binary([
                            <<"Downstream browser service returned HTTP ">>,
                            integer_to_binary(Status),
                            <<" for action '">>, Action, <<"': ">>,
                            truncate_bin(RespBody, 512)
                        ]),
                        {error, <<"downstream_error">>, Msg};
                    {error, Code, Msg} ->
                        inc_stat(errors),
                        {error, Code, Msg}
                end
            end)
    end.

do_fetch(Payload, Meta) ->
    with_downstream(Meta, fun(Cfg) ->
        Method = normalize_http_method(maps:get(<<"method">>, Payload, <<"GET">>)),
        RawTarget = pick_first_binary(Payload, [<<"url">>, <<"path">>], <<"/">>),
        {Path, QueryStr} = extract_path_and_query(RawTarget),
        ReqHdrs = normalize_headers_map(maps:get(<<"headers">>, Payload, #{})),
        case extract_request_body(Payload) of
            {ok, ReqBody} ->
                case proxy_http(Cfg, Method, Path, QueryStr, ReqHdrs, ReqBody) of
                    {ok, Status, RespHdrs, RespBody} ->
                        CT = maps:get(<<"content-type">>, RespHdrs, <<"application/octet-stream">>),
                        Base = #{
                            <<"status">> => Status,
                            <<"headers">> => RespHdrs,
                            <<"content_type">> => CT,
                            <<"body_base64">> => base64:encode(RespBody),
                            <<"byte_length">> => byte_size(RespBody),
                            <<"provider">> => maps:get(provider, Cfg)
                        },
                        Result = case is_text_content_type(CT) of
                            true -> Base#{<<"body">> => RespBody};
                            false -> Base
                        end,
                        {ok, Result};
                    {error, Code, Msg} ->
                        inc_stat(errors),
                        {error, Code, Msg}
                end;
            {error, Code, Msg} ->
                {error, Code, Msg}
        end
    end).

do_acquire_session(Payload, Meta) ->
    with_downstream(Meta, fun(Cfg) ->
        Provider = maps:get(provider, Cfg),
        CleanPayload = strip_internal_keys(workerd_rpc_config:ensure_map(Payload)),
        Result = case Provider of
            <<"cdp">> ->
                acquire_via_cdp(Cfg);
            _ ->
                ReqBody = workerd_rpc_config:json_encode(CleanPayload),
                ReqHdrs = #{
                    <<"content-type">> => <<"application/json">>,
                    <<"accept">> => <<"application/json">>
                },
                case proxy_http(Cfg, <<"POST">>, <<"/sessions">>, <<>>, ReqHdrs, ReqBody) of
                    {ok, Status, _Hdrs, Body} when Status >= 200, Status < 300 ->
                        {ok, build_session_result(Cfg, Body)};
                    {ok, Status, _Hdrs, _Body} when Status =:= 404; Status =:= 405 ->
                        acquire_via_cdp(Cfg);
                    {ok, Status, _Hdrs, Body} ->
                        inc_stat(errors),
                        {error, <<"downstream_error">>,
                         iolist_to_binary([
                             <<"Downstream browser service failed to acquire session (HTTP ">>,
                             integer_to_binary(Status), <<"): ">>,
                             truncate_bin(Body, 512)
                         ])};
                    {error, Code, Msg} ->
                        inc_stat(errors),
                        {error, Code, Msg}
                end
        end,
        case Result of
            {ok, _} ->
                inc_stat(sessions_acquired),
                Result;
            Err ->
                Err
        end
    end).

do_sessions(_Payload, Meta) ->
    with_downstream(Meta, fun(Cfg) ->
        Provider = maps:get(provider, Cfg),
        Path = case Provider of
            <<"cdp">> -> <<"/json/list">>;
            _ -> <<"/sessions">>
        end,
        case proxy_http(Cfg, <<"GET">>, Path, <<>>, #{<<"accept">> => <<"application/json">>}, <<>>) of
            {ok, Status, _Hdrs, Body} when Status >= 200, Status < 300 ->
                Parsed = decode_json_or_raw(Body),
                Sessions = case Parsed of
                    List when is_list(List) -> List;
                    #{<<"sessions">> := List} when is_list(List) -> List;
                    Map when is_map(Map) -> [Map];
                    _ -> []
                end,
                {ok, #{
                    <<"sessions">> => Sessions,
                    <<"count">> => length(Sessions),
                    <<"provider">> => Provider
                }};
            {ok, Status, _Hdrs, Body} ->
                inc_stat(errors),
                {error, <<"downstream_error">>,
                 iolist_to_binary([
                     <<"Downstream browser sessions query failed (HTTP ">>,
                     integer_to_binary(Status), <<"): ">>,
                     truncate_bin(Body, 512)
                 ])};
            {error, Code, Msg} ->
                inc_stat(errors),
                {error, Code, Msg}
        end
    end).

do_limits(_Payload, Meta) ->
    with_downstream(Meta, fun(Cfg) ->
        Provider = maps:get(provider, Cfg),
        Headers = #{<<"accept">> => <<"application/json">>},
        case proxy_http(Cfg, <<"GET">>, <<"/limits">>, <<>>, Headers, <<>>) of
            {ok, Status, _Hdrs, Body} when Status >= 200, Status < 300 ->
                {ok, format_limits_response(Provider, Body)};
            {ok, 404, _Hdrs, _Body} ->
                case proxy_http(Cfg, <<"GET">>, <<"/pressure">>, <<>>, Headers, <<>>) of
                    {ok, PStatus, _PHdrs, PBody} when PStatus >= 200, PStatus < 300 ->
                        {ok, format_limits_response(Provider, PBody)};
                    {ok, PStatus, _PHdrs, PBody} ->
                        inc_stat(errors),
                        {error, <<"downstream_error">>,
                         iolist_to_binary([
                             <<"Downstream browser limits/pressure query failed (HTTP ">>,
                             integer_to_binary(PStatus), <<"): ">>,
                             truncate_bin(PBody, 512)
                         ])};
                    {error, Code, Msg} ->
                        inc_stat(errors),
                        {error, Code, Msg}
                end;
            {ok, Status, _Hdrs, Body} ->
                inc_stat(errors),
                {error, <<"downstream_error">>,
                 iolist_to_binary([
                     <<"Downstream browser limits query failed (HTTP ">>,
                     integer_to_binary(Status), <<"): ">>,
                     truncate_bin(Body, 512)
                 ])};
            {error, Code, Msg} ->
                inc_stat(errors),
                {error, Code, Msg}
        end
    end).

%%%===================================================================
%%% Downstream Execution Helpers
%%%===================================================================

with_downstream(Meta, Fun) ->
    case resolve_config(Meta) of
        {error, Code, Msg} ->
            {error, Code, Msg};
        {ok, Cfg} ->
            inc_stat(requests),
            Fun(Cfg)
    end.

acquire_via_cdp(Cfg) ->
    case proxy_http(Cfg, <<"GET">>, <<"/json/version">>, <<>>, #{<<"accept">> => <<"application/json">>}, <<>>) of
        {ok, Status, _Hdrs, Body} when Status >= 200, Status < 300 ->
            {ok, build_session_result(Cfg, Body)};
        {ok, Status, _Hdrs, Body} ->
            inc_stat(errors),
            {error, <<"downstream_error">>,
             iolist_to_binary([
                 <<"Downstream CDP /json/version returned HTTP ">>,
                 integer_to_binary(Status), <<": ">>,
                 truncate_bin(Body, 512)
             ])};
        {error, Code, Msg} ->
            inc_stat(errors),
            {error, Code, Msg}
    end.

build_session_result(Cfg, RawBody) ->
    Decoded = decode_json_or_raw(RawBody),
    Provider = maps:get(provider, Cfg),
    Endpoint = maps:get(endpoint, Cfg),
    Token = maps:get(token, Cfg),
    SessionId = case Decoded of
        M when is_map(M) ->
            pick_first_binary(M, [<<"sessionId">>, <<"session_id">>, <<"id">>], generate_session_id());
        _ ->
            generate_session_id()
    end,
    WsEndpoint = case Decoded of
        M2 when is_map(M2) ->
            case pick_first_binary(
                M2,
                [<<"wsEndpoint">>, <<"ws_endpoint">>, <<"webSocketDebuggerUrl">>, <<"browserWSEndpoint">>, <<"websocket_url">>],
                <<>>
            ) of
                <<>> -> derive_ws_endpoint(Endpoint, Token, SessionId);
                Found -> Found
            end;
        _ ->
            derive_ws_endpoint(Endpoint, Token, SessionId)
    end,
    #{
        <<"sessionId">> => SessionId,
        <<"wsEndpoint">> => WsEndpoint,
        <<"provider">> => Provider,
        <<"endpoint">> => Endpoint,
        <<"acquiredAt">> => workerd_rpc_config:iso8601_now(),
        <<"raw">> => Decoded
    }.

format_quick_action_response(Action, Status, RespHdrs, RespBody, Cfg) ->
    CT = maps:get(<<"content-type">>, RespHdrs, <<"application/octet-stream">>),
    Base = #{
        <<"action">> => Action,
        <<"status">> => Status,
        <<"content_type">> => CT,
        <<"headers">> => RespHdrs,
        <<"byte_length">> => byte_size(RespBody),
        <<"provider">> => maps:get(provider, Cfg)
    },
    case is_json_content_type(CT) of
        true ->
            case workerd_rpc_config:json_decode(RespBody) of
                {ok, Decoded} ->
                    Base#{<<"encoding">> => <<"json">>, <<"data">> => Decoded};
                _ ->
                    Base#{<<"encoding">> => <<"utf8">>, <<"content">> => RespBody, <<"text">> => RespBody}
            end;
        false ->
            case is_text_content_type(CT) of
                true ->
                    Base#{<<"encoding">> => <<"utf8">>, <<"content">> => RespBody, <<"text">> => RespBody};
                false ->
                    Base#{<<"encoding">> => <<"base64">>, <<"data_base64">> => base64:encode(RespBody)}
            end
    end.

format_limits_response(Provider, RawBody) ->
    case decode_json_or_raw(RawBody) of
        M when is_map(M) ->
            M#{<<"provider">> => Provider};
        Other ->
            #{<<"provider">> => Provider, <<"limits">> => Other}
    end.

proxy_http(Cfg, MethodBin, Path, QueryStr, ReqHdrsMap, BodyBin) ->
    _ = application:ensure_all_started(inets),
    _ = application:ensure_all_started(ssl),
    Url = build_downstream_url(Cfg, Path, QueryStr),
    Token = maps:get(token, Cfg),
    TimeoutMs = maps:get(timeout_ms, Cfg),
    MethodAtom = method_to_httpc_atom(MethodBin),
    FilteredHdrs = filter_outbound_headers(ReqHdrsMap),
    AuthHdrs = case Token of
        <<>> -> FilteredHdrs;
        _ ->
            case maps:is_key(<<"authorization">>, FilteredHdrs) of
                true -> FilteredHdrs;
                false -> FilteredHdrs#{<<"authorization">> => <<"Bearer ", Token/binary>>}
            end
    end,
    ContentType = binary_to_list(maps:get(<<"content-type">>, AuthHdrs, <<"application/json">>)),
    HdrList = [
        {binary_to_list(K), binary_to_list(V)}
        || {K, V} <- maps:to_list(AuthHdrs),
           K =/= <<"content-type">> orelse MethodAtom =:= get orelse MethodAtom =:= head
    ],
    Request = case MethodAtom of
        M when M =:= get; M =:= head; M =:= options ->
            {Url, HdrList};
        delete when BodyBin =:= <<>> ->
            {Url, HdrList};
        _ ->
            {Url, HdrList, ContentType, BodyBin}
    end,
    HttpOpts0 = [
        {timeout, TimeoutMs},
        {connect_timeout, min(TimeoutMs, 10000)},
        {autoredirect, false}
    ],
    HttpOpts = case maps:get(insecure_skip_verify, Cfg, false) of
        true -> [{ssl, [{verify, verify_none}]} | HttpOpts0];
        false -> HttpOpts0
    end,
    case httpc:request(MethodAtom, Request, HttpOpts, [{body_format, binary}]) of
        {ok, {{_HttpVer, Status, _Reason}, RespHdrs, RespBody}} ->
            RespHdrMap = lists:foldl(
                fun({K, V}, Acc) ->
                    KeyBin = string:lowercase(workerd_rpc_config:to_binary(K)),
                    ValBin = workerd_rpc_config:to_binary(V),
                    Acc#{KeyBin => ValBin}
                end,
                #{},
                RespHdrs
            ),
            {ok, Status, RespHdrMap, RespBody};
        {error, Reason} ->
            Msg = iolist_to_binary(io_lib:format(
                "Failed to reach downstream browser service at ~s: ~p",
                [maps:get(endpoint, Cfg), Reason]
            )),
            {error, <<"downstream_unreachable">>, Msg}
    end.

%%%===================================================================
%%% Configuration Helpers
%%%===================================================================

is_downstream_configured(Meta) ->
    case resolve_config(Meta) of
        {ok, _} -> true;
        _ -> false
    end.

current_provider(Meta) ->
    CfgMap = binding_cfg_from_meta(Meta),
    Raw = first_non_empty([
        os_env_bin("BINDING_BROWSER_RUN_PROVIDER"),
        pick_first_binary(CfgMap, [<<"provider">>], <<>>)
    ], ?DEFAULT_PROVIDER),
    string:lowercase(string:trim(Raw)).

resolve_config(Meta) ->
    CfgMap = binding_cfg_from_meta(Meta),
    RawEndpoint = first_non_empty([
        os_env_bin("BINDING_BROWSER_RUN_ENDPOINT"),
        pick_first_binary(CfgMap, [<<"endpoint">>, <<"url">>, <<"baseUrl">>], <<>>)
    ], <<>>),
    case normalize_http_endpoint(RawEndpoint) of
        <<>> ->
            {error, <<"downstream_not_configured">>, ?DOWNSTREAM_HINT};
        Endpoint ->
            Token = first_non_empty([
                os_env_bin("BINDING_BROWSER_RUN_TOKEN"),
                pick_first_binary(CfgMap, [<<"token">>, <<"apiKey">>], <<>>)
            ], <<>>),
            Provider = current_provider(Meta),
            TimeoutMs = max(500, resolve_timeout_ms(CfgMap)),
            Insecure = maps:get(<<"insecure_skip_verify">>, CfgMap,
                                maps:get(<<"insecureSkipVerify">>, CfgMap, false)) =:= true,
            {ok, #{
                endpoint => Endpoint,
                raw_endpoint => string:trim(RawEndpoint, trailing, "/"),
                token => Token,
                provider => Provider,
                timeout_ms => TimeoutMs,
                insecure_skip_verify => Insecure
            }}
    end.

binding_cfg_from_meta(Meta) when is_map(Meta) ->
    GlobalCfg = workerd_rpc_config:binding_config(<<"browser_run">>),
    case maps:get(<<"config">>, Meta, undefined) of
        M when is_map(M) -> maps:merge(GlobalCfg, M);
        _ -> GlobalCfg
    end;
binding_cfg_from_meta(_) ->
    workerd_rpc_config:binding_config(<<"browser_run">>).

resolve_timeout_ms(CfgMap) ->
    case os_env_bin("BINDING_BROWSER_RUN_TIMEOUT_MS") of
        <<>> ->
            workerd_rpc_config:to_integer(
                maps:get(<<"timeout_ms">>, CfgMap, maps:get(<<"timeoutMs">>, CfgMap, ?DEFAULT_TIMEOUT_MS)),
                ?DEFAULT_TIMEOUT_MS
            );
        Val ->
            workerd_rpc_config:to_integer(Val, ?DEFAULT_TIMEOUT_MS)
    end.

normalize_http_endpoint(<<>>) ->
    <<>>;
normalize_http_endpoint(Raw) ->
    Trimmed = string:trim(string:trim(Raw), trailing, "/"),
    case Trimmed of
        <<>> -> <<>>;
        <<"ws://", Rest/binary>> -> <<"http://", Rest/binary>>;
        <<"wss://", Rest/binary>> -> <<"https://", Rest/binary>>;
        <<"http://", _/binary>> -> Trimmed;
        <<"https://", _/binary>> -> Trimmed;
        Other -> <<"http://", Other/binary>>
    end.

build_downstream_url(Cfg, Path, QueryStr) ->
    Endpoint = maps:get(endpoint, Cfg),
    Provider = maps:get(provider, Cfg),
    Token = maps:get(token, Cfg),
    NormPath = case Path of
        <<>> -> <<"/">>;
        <<"/", _/binary>> -> Path;
        Other -> <<"/", Other/binary>>
    end,
    FinalQuery = maybe_append_browserless_token(Provider, Token, QueryStr),
    UrlBin = case FinalQuery of
        <<>> -> <<Endpoint/binary, NormPath/binary>>;
        _ -> <<Endpoint/binary, NormPath/binary, "?", FinalQuery/binary>>
    end,
    binary_to_list(UrlBin).

maybe_append_browserless_token(<<"browserless">>, Token, QueryStr) when Token =/= <<>> ->
    case has_query_param(QueryStr, <<"token">>) of
        true ->
            QueryStr;
        false ->
            EncodedTok = iolist_to_binary(uri_string:compose_query([{<<"token">>, Token}])),
            case QueryStr of
                <<>> -> EncodedTok;
                _ -> <<QueryStr/binary, "&", EncodedTok/binary>>
            end
    end;
maybe_append_browserless_token(_Provider, _Token, QueryStr) ->
    QueryStr.

has_query_param(<<>>, _Param) ->
    false;
has_query_param(QueryStr, Param) ->
    case uri_string:dissect_query(QueryStr) of
        Pairs when is_list(Pairs) ->
            lists:any(
                fun
                    ({K, _}) -> string:lowercase(workerd_rpc_config:to_binary(K)) =:= Param;
                    (K) -> string:lowercase(workerd_rpc_config:to_binary(K)) =:= Param
                end,
                Pairs
            );
        _ ->
            false
    end.

derive_ws_endpoint(Endpoint, Token, SessionId) ->
    WsBase = case Endpoint of
        <<"https://", Rest/binary>> -> <<"wss://", Rest/binary>>;
        <<"http://", Rest/binary>> -> <<"ws://", Rest/binary>>;
        Other -> Other
    end,
    Params0 = case Token of
        <<>> -> [];
        _ -> [{<<"token">>, Token}]
    end,
    Params = case SessionId of
        <<>> -> Params0;
        _ -> Params0 ++ [{<<"sessionId">>, SessionId}]
    end,
    case Params of
        [] -> WsBase;
        _ ->
            Qs = iolist_to_binary(uri_string:compose_query(Params)),
            <<WsBase/binary, "?", Qs/binary>>
    end.

quick_action_path(_Provider, Action) ->
    <<"/", Action/binary>>.

%%%===================================================================
%%% Parsing & Formatting Helpers
%%%===================================================================

extract_path_and_query(Raw) when is_binary(Raw) ->
    Trimmed = string:trim(Raw),
    case Trimmed of
        <<>> ->
            {<<"/">>, <<>>};
        <<"/", _/binary>> ->
            split_path_query(Trimmed);
        _ ->
            case binary:match(Trimmed, <<"://">>) of
                nomatch ->
                    split_path_query(<<"/", Trimmed/binary>>);
                _ ->
                    case uri_string:parse(Trimmed) of
                        Map when is_map(Map) ->
                            P = case maps:get(path, Map, <<>>) of
                                <<>> -> <<"/">>;
                                PathBin -> PathBin
                            end,
                            Q = maps:get(query, Map, <<>>),
                            {P, Q};
                        _ ->
                            {<<"/">>, <<>>}
                    end
            end
    end;
extract_path_and_query(Other) ->
    extract_path_and_query(workerd_rpc_config:to_binary(Other)).

split_path_query(Bin) ->
    case binary:split(Bin, <<"?">>) of
        [P, Q] -> {P, Q};
        [P] -> {P, <<>>}
    end.

extract_request_body(Payload) ->
    case maps:get(<<"body_base64">>, Payload, undefined) of
        B64 when is_binary(B64), B64 =/= <<>> ->
            try
                {ok, base64:decode(B64)}
            catch
                _:_ -> {error, <<"invalid_body">>, <<"Invalid base64 in body_base64">>}
            end;
        _ ->
            case maps:get(<<"body">>, Payload, undefined) of
                undefined -> {ok, <<>>};
                null -> {ok, <<>>};
                Bin when is_binary(Bin) -> {ok, Bin};
                Map when is_map(Map) -> {ok, workerd_rpc_config:json_encode(Map)};
                List when is_list(List) -> {ok, workerd_rpc_config:json_encode(List)};
                Other -> {ok, workerd_rpc_config:to_binary(Other)}
            end
    end.

normalize_headers_map(Map) when is_map(Map) ->
    maps:fold(
        fun(K, V, Acc) ->
            Acc#{string:lowercase(workerd_rpc_config:to_binary(K)) => workerd_rpc_config:to_binary(V)}
        end,
        #{},
        Map
    );
normalize_headers_map(_) ->
    #{}.

filter_outbound_headers(Headers) ->
    maps:fold(
        fun(K, V, Acc) ->
            LK = string:lowercase(workerd_rpc_config:to_binary(K)),
            case lists:member(LK, [
                <<"host">>,
                <<"content-length">>,
                <<"connection">>,
                <<"transfer-encoding">>,
                <<"x-workerd-operator-token">>
            ]) of
                true -> Acc;
                false -> Acc#{LK => workerd_rpc_config:to_binary(V)}
            end
        end,
        #{},
        Headers
    ).

normalize_action(Action) ->
    string:lowercase(string:trim(workerd_rpc_config:to_binary(Action))).

normalize_http_method(M) ->
    string:uppercase(string:trim(workerd_rpc_config:to_binary(M))).

method_to_httpc_atom(<<"GET">>) -> get;
method_to_httpc_atom(<<"POST">>) -> post;
method_to_httpc_atom(<<"PUT">>) -> put;
method_to_httpc_atom(<<"PATCH">>) -> patch;
method_to_httpc_atom(<<"DELETE">>) -> delete;
method_to_httpc_atom(<<"HEAD">>) -> head;
method_to_httpc_atom(<<"OPTIONS">>) -> options;
method_to_httpc_atom(_) -> get.

is_json_content_type(CT) ->
    Low = string:lowercase(CT),
    binary:match(Low, <<"application/json">>) =/= nomatch orelse
        binary:match(Low, <<"+json">>) =/= nomatch.

is_text_content_type(CT) ->
    Low = string:lowercase(CT),
    is_json_content_type(Low) orelse
        binary:match(Low, <<"text/">>) =/= nomatch orelse
        binary:match(Low, <<"application/javascript">>) =/= nomatch orelse
        binary:match(Low, <<"application/xml">>) =/= nomatch.

decode_json_or_raw(<<>>) ->
    #{};
decode_json_or_raw(Bin) ->
    case workerd_rpc_config:json_decode(Bin) of
        {ok, Decoded} -> Decoded;
        _ -> Bin
    end.

strip_internal_keys(Map) ->
    maps:without([<<"worker">>, <<"namespace">>, <<"binding_name">>, <<"binding_type">>], Map).

encode_query_map(Map) when is_map(Map), map_size(Map) > 0 ->
    Pairs = [{workerd_rpc_config:to_binary(K), workerd_rpc_config:to_binary(V)} || {K, V} <- maps:to_list(Map)],
    iolist_to_binary(uri_string:compose_query(Pairs));
encode_query_map(_) ->
    <<>>.

generate_session_id() ->
    Bytes = crypto:strong_rand_bytes(12),
    <<"brs_", (string:lowercase(binary:encode_hex(Bytes)))/binary>>.

os_env_bin(Key) ->
    case os:getenv(Key) of
        false -> <<>>;
        Val -> list_to_binary(string:trim(Val))
    end.

first_non_empty([], Default) ->
    Default;
first_non_empty([<<>> | Rest], Default) ->
    first_non_empty(Rest, Default);
first_non_empty([undefined | Rest], Default) ->
    first_non_empty(Rest, Default);
first_non_empty([Val | _], _Default) ->
    Val.

pick_first_binary(_Map, [], Default) ->
    Default;
pick_first_binary(Map, [K | Rest], Default) ->
    case maps:get(K, Map, undefined) of
        undefined -> pick_first_binary(Map, Rest, Default);
        null -> pick_first_binary(Map, Rest, Default);
        <<>> -> pick_first_binary(Map, Rest, Default);
        "" -> pick_first_binary(Map, Rest, Default);
        Val -> string:trim(workerd_rpc_config:to_binary(Val))
    end.

truncate_bin(Bin, Max) when byte_size(Bin) > Max ->
    <<Prefix:Max/binary, _/binary>> = Bin,
    <<Prefix/binary, "...">>;
truncate_bin(Bin, _Max) ->
    Bin.

rpc_to_http({ok, Result}) ->
    Body = workerd_rpc_config:json_encode(#{<<"ok">> => true, <<"result">> => Result}),
    {reply, 200, [{<<"Content-Type">>, <<"application/json">>}], Body};
rpc_to_http({error, <<"downstream_not_configured">> = Code, Msg}) ->
    http_error_reply(412, Code, Msg);
rpc_to_http({error, <<"binding_disabled">> = Code, Msg}) ->
    http_error_reply(403, Code, Msg);
rpc_to_http({error, <<"downstream_unreachable">> = Code, Msg}) ->
    http_error_reply(502, Code, Msg);
rpc_to_http({error, Code, Msg}) ->
    http_error_reply(400, Code, Msg).

http_error_reply(Status, Code, Msg) ->
    Body = workerd_rpc_config:json_encode(#{
        <<"ok">> => false,
        <<"error">> => #{<<"code">> => Code, <<"message">> => Msg}
    }),
    {reply, Status, [{<<"Content-Type">>, <<"application/json">>}], Body}.

%%%===================================================================
%%% ETS Stats Table
%%%===================================================================

ensure_stats_table() ->
    case ets:whereis(?STATS_TAB) of
        undefined ->
            try
                ets:new(?STATS_TAB, [named_table, public, set, {read_concurrency, true}, {write_concurrency, true}]),
                ok
            catch
                error:badarg -> ok
            end;
        _ ->
            ok
    end.

inc_stat(Key) ->
    case ets:whereis(?STATS_TAB) of
        undefined -> ok;
        _ ->
            _ = ets:update_counter(?STATS_TAB, Key, {2, 1}, {Key, 0}),
            ok
    end.

stat_value(Key) ->
    case ets:whereis(?STATS_TAB) of
        undefined -> 0;
        _ ->
            case ets:lookup(?STATS_TAB, Key) of
                [{_, Val}] -> Val;
                [] -> 0
            end
    end.
