-module(workerd_binding_ai_tests).
-include_lib("eunit/include/eunit.hrl").

%%%===================================================================
%%% EUnit Suite for workerd_binding_ai (Cloudflare Workers AI Connector)
%%%===================================================================

ai_binding_test_() ->
    {setup,
     fun() ->
         clear_ai_env(),
         _ = application:load(workerd_rpc),
         application:set_env(workerd_rpc, tcp_port, 0),
         application:set_env(workerd_rpc, http_port, 0),
         application:set_env(workerd_rpc, auth_token, <<>>),
         application:set_env(workerd_rpc, federation_peers, []),
         {ok, _} = application:ensure_all_started(workerd_rpc),
         {ok, _} = workerd_native_bindings:refresh(),
         #{http_port => workerd_rpc_http:port()}
     end,
     fun(_Ctx) ->
         clear_ai_env(),
         application:stop(workerd_rpc)
     end,
     fun(Ctx) ->
         [
             {"Auto-discovery, catalog downstream metadata & 412 when unconfigured",
              fun() -> test_unconfigured_412(Ctx) end},
             {"OpenAI-compatible chat, completions, embeddings, images & models via real local HTTP mock",
              fun() -> test_openai_compatible_downstream(Ctx) end},
             {"Per-model routing (Ollama + Anthropic + OpenAI) via BINDING_AI_MODELS_JSON & unconfigured model 412",
              fun() -> test_per_model_multi_provider_routing(Ctx) end},
             {"AI Gateway logging (run + list/get/patch) & downstream HTTP error handling",
              fun() -> test_gateway_logs_and_errors(Ctx) end},
             {"Feature toggle BINDING_AI_ENABLED=false returns HTTP 403 binding_disabled",
              fun() -> test_disabled_403(Ctx) end}
         ]
     end}.

%%%===================================================================
%%% 1. Auto-Discovery & 412 downstream_not_configured
%%%===================================================================

test_unconfigured_412(#{http_port := Port}) ->
    clear_ai_env(),
    Info = workerd_binding_ai:info(),
    ?assertEqual(<<"ai">>, maps:get(key, Info)),
    ?assertEqual(true, maps:get(requires_downstream, Info)),
    ?assertEqual(false, maps:get(downstream_configured, Info)),
    ?assertNotEqual(<<>>, maps:get(downstream_hint, Info)),

    %% Auto-discovered by workerd_native_bindings catalog
    {ok, CatEntry} = workerd_native_bindings:get_binding(<<"ai">>),
    ?assertEqual(true, maps:get(<<"implemented">>, CatEntry)),
    ?assertEqual(true, maps:get(<<"requires_downstream">>, CatEntry)),
    ?assertEqual(false, maps:get(<<"downstream_configured">>, CatEntry)),

    %% HTTP POST /rpc/v1/native/ai/run returns 412 downstream_not_configured
    {412, RunResp} = http_json(post, Port, "/rpc/v1/native/ai/run", #{
        <<"model">> => <<"@cf/meta/llama-3.1-8b-instruct">>,
        <<"inputs">> => #{<<"prompt">> => <<"Hello">>}
    }),
    ?assertEqual(false, maps:get(<<"ok">>, RunResp)),
    ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, RunResp))),

    %% HTTP POST /rpc/v1/native/ai/models returns 412 downstream_not_configured
    {412, ModelsResp} = http_json(post, Port, "/rpc/v1/native/ai/models", #{}),
    ?assertEqual(false, maps:get(<<"ok">>, ModelsResp)),
    ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, ModelsResp))),

    %% HTTP POST /rpc/v1/native/ai/gateway_log returns 412 downstream_not_configured
    {412, GwResp} = http_json(post, Port, "/rpc/v1/native/ai/gateway_log", #{<<"action">> => <<"list">>}),
    ?assertEqual(false, maps:get(<<"ok">>, GwResp)),
    ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, GwResp))).

%%%===================================================================
%%% 2. OpenAI-Compatible Downstream (Chat, Embeddings, Images, Models)
%%%===================================================================

test_openai_compatible_downstream(#{http_port := Port}) ->
    clear_ai_env(),
    Self = self(),
    {MockPid, MockPort} = start_mock_ai_server(fun(Method, Path, Headers, Body) ->
        Self ! {mock_req, Method, Path, Headers, Body},
        case {Method, Path} of
            {<<"POST">>, <<"/v1/chat/completions">>} ->
                {ok, ReqJson} = workerd_rpc_config:json_decode(Body),
                ReqModel = maps:get(<<"model">>, ReqJson),
                Msgs = maps:get(<<"messages">>, ReqJson),
                LastMsg = lists:last(Msgs),
                Content = maps:get(<<"content">>, LastMsg, <<>>),
                {200, workerd_rpc_config:json_encode(#{
                    <<"id">> => <<"chatcmpl-123">>,
                    <<"model">> => ReqModel,
                    <<"choices">> => [
                        #{
                            <<"index">> => 0,
                            <<"message">> => #{
                                <<"role">> => <<"assistant">>,
                                <<"content">> => <<"Reply: ", Content/binary>>
                            },
                            <<"finish_reason">> => <<"stop">>
                        }
                    ],
                    <<"usage">> => #{
                        <<"prompt_tokens">> => 11,
                        <<"completion_tokens">> => 7,
                        <<"total_tokens">> => 18
                    }
                })};
            {<<"POST">>, <<"/v1/embeddings">>} ->
                {ok, ReqJson} = workerd_rpc_config:json_decode(Body),
                Inputs = maps:get(<<"input">>, ReqJson),
                Data = [
                    #{<<"index">> => Idx, <<"embedding">> => [0.1 * (Idx + 1), 0.2, 0.3]}
                    || {Idx, _} <- lists:enumerate(0, Inputs)
                ],
                {200, workerd_rpc_config:json_encode(#{
                    <<"model">> => maps:get(<<"model">>, ReqJson),
                    <<"data">> => Data,
                    <<"usage">> => #{<<"prompt_tokens">> => 6, <<"total_tokens">> => 6}
                })};
            {<<"POST">>, <<"/v1/images/generations">>} ->
                {200, workerd_rpc_config:json_encode(#{
                    <<"data">> => [#{<<"b64_json">> => <<"aW1hZ2UtYnl0ZXM=">>}]
                })};
            {<<"GET">>, <<"/v1/models">>} ->
                {200, workerd_rpc_config:json_encode(#{
                    <<"data">> => [
                        #{<<"id">> => <<"gpt-4o-mini">>},
                        #{<<"id">> => <<"text-embedding-3-small">>}
                    ]
                })};
            _ ->
                {404, <<"{\"error\":\"not_found\"}">>}
        end
    end),
    try
        BaseUrl = lists:flatten(io_lib:format("http://127.0.0.1:~p/v1", [MockPort])),
        true = os:putenv("BINDING_AI_BASE_URL", BaseUrl),
        true = os:putenv("BINDING_AI_API_KEY", "sk-test-secret-123"),

        %% Catalog now dynamically reports downstream_configured = true
        {ok, CatEntry} = workerd_native_bindings:get_binding(<<"ai">>),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, CatEntry)),
        ?assertEqual(<<"openai">>, maps:get(<<"downstream_provider">>, CatEntry)),

        %% 1) Chat completions via { prompt }
        {200, ChatResp} = http_json(post, Port, "/rpc/v1/native/ai/run", #{
            <<"model">> => <<"@cf/meta/llama-3.1-8b-instruct">>,
            <<"inputs">> => #{<<"prompt">> => <<"What is 2+2?">>, <<"temperature">> => 0.2}
        }),
        ?assertEqual(true, maps:get(<<"ok">>, ChatResp)),
        ChatRes = maps:get(<<"result">>, ChatResp),
        ?assertEqual(<<"Reply: What is 2+2?">>, maps:get(<<"response">>, ChatRes)),
        ?assertEqual(<<"@cf/meta/llama-3.1-8b-instruct">>, maps:get(<<"model">>, ChatRes)),
        ?assertEqual(18, maps:get(<<"total_tokens">>, maps:get(<<"usage">>, ChatRes))),

        %% Verify Authorization header reached the mock downstream server
        receive
            {mock_req, <<"POST">>, <<"/v1/chat/completions">>, Hdrs, _} ->
                ?assertEqual(<<"Bearer sk-test-secret-123">>, maps:get(<<"authorization">>, Hdrs))
        after 2000 ->
            error(missing_mock_chat_req)
        end,

        %% 2) Embeddings via { text: [...] }
        {200, EmbResp} = http_json(post, Port, "/rpc/v1/native/ai/run", #{
            <<"model">> => <<"@cf/baai/bge-base-en-v1.5">>,
            <<"inputs">> => #{<<"text">> => [<<"hello">>, <<"world">>]}
        }),
        ?assertEqual(true, maps:get(<<"ok">>, EmbResp)),
        EmbRes = maps:get(<<"result">>, EmbResp),
        ?assertEqual([2, 3], maps:get(<<"shape">>, EmbRes)),
        ?assertEqual(2, length(maps:get(<<"data">>, EmbRes))),

        %% 3) Image generation
        {200, ImgResp} = http_json(post, Port, "/rpc/v1/native/ai/run", #{
            <<"model">> => <<"@cf/stabilityai/stable-diffusion-xl-base-1.0">>,
            <<"inputs">> => #{<<"prompt">> => <<"cyberpunk skyline">>}
        }),
        ?assertEqual(true, maps:get(<<"ok">>, ImgResp)),
        ?assertEqual(<<"aW1hZ2UtYnl0ZXM=">>, maps:get(<<"image">>, maps:get(<<"result">>, ImgResp))),

        %% 4) Models listing + search filter
        {200, ModResp} = http_json(post, Port, "/rpc/v1/native/ai/models", #{<<"search">> => <<"gpt">>}),
        ?assertEqual(true, maps:get(<<"ok">>, ModResp)),
        ModRes = maps:get(<<"result">>, ModResp),
        ?assertEqual(1, maps:get(<<"count">>, ModRes)),
        [OnlyMod] = maps:get(<<"models">>, ModRes),
        ?assertEqual(<<"gpt-4o-mini">>, maps:get(<<"id">>, OnlyMod))
    after
        MockPid ! stop,
        clear_ai_env()
    end.

%%%===================================================================
%%% 3. Per-Model Routing (Ollama + Anthropic) & Unconfigured Model 412
%%%===================================================================

test_per_model_multi_provider_routing(#{http_port := Port}) ->
    clear_ai_env(),
    Self = self(),
    {MockPid, MockPort} = start_mock_ai_server(fun(Method, Path, Headers, Body) ->
        Self ! {multi_req, Method, Path, Headers, Body},
        case {Method, Path} of
            {<<"POST">>, <<"/api/chat">>} ->
                {200, workerd_rpc_config:json_encode(#{
                    <<"model">> => <<"llama3.1:8b">>,
                    <<"message">> => #{<<"role">> => <<"assistant">>, <<"content">> => <<"Hello from Ollama">>},
                    <<"prompt_eval_count">> => 9,
                    <<"eval_count">> => 4
                })};
            {<<"POST">>, <<"/v1/messages">>} ->
                {200, workerd_rpc_config:json_encode(#{
                    <<"model">> => <<"claude-3-5-sonnet-20241022">>,
                    <<"content">> => [#{<<"type">> => <<"text">>, <<"text">> => <<"Hello from Anthropic">>}],
                    <<"usage">> => #{<<"input_tokens">> => 12, <<"output_tokens">> => 5}
                })};
            _ ->
                {404, <<"{\"error\":\"not_found\"}">>}
        end
    end),
    try
        Endpoint = iolist_to_binary(io_lib:format("http://127.0.0.1:~p", [MockPort])),
        ModelsJson = workerd_rpc_config:json_encode(#{
            <<"@cf/meta/llama-3.1-8b-instruct">> => #{
                <<"provider">> => <<"ollama">>,
                <<"endpoint">> => Endpoint,
                <<"model">> => <<"llama3.1:8b">>
            },
            <<"@cf/anthropic/claude-sonnet">> => #{
                <<"provider">> => <<"anthropic">>,
                <<"endpoint">> => Endpoint,
                <<"model">> => <<"claude-3-5-sonnet-20241022">>,
                <<"api_key">> => <<"sk-ant-key-99">>
            }
        }),
        true = os:putenv("BINDING_AI_MODELS_JSON", binary_to_list(ModelsJson)),

        %% 1) Ollama route
        {200, OlResp} = http_json(post, Port, "/rpc/v1/native/ai/run", #{
            <<"model">> => <<"@cf/meta/llama-3.1-8b-instruct">>,
            <<"inputs">> => #{<<"messages">> => [#{<<"role">> => <<"user">>, <<"content">> => <<"Hi">>}]}
        }),
        OlRes = maps:get(<<"result">>, OlResp),
        ?assertEqual(<<"Hello from Ollama">>, maps:get(<<"response">>, OlRes)),
        ?assertEqual(<<"ollama">>, maps:get(<<"provider">>, OlRes)),
        ?assertEqual(13, maps:get(<<"total_tokens">>, maps:get(<<"usage">>, OlRes))),

        %% 2) Anthropic route (verifies x-api-key, anthropic-version, system prompt split)
        {200, AnResp} = http_json(post, Port, "/rpc/v1/native/ai/run", #{
            <<"model">> => <<"@cf/anthropic/claude-sonnet">>,
            <<"inputs">> => #{
                <<"messages">> => [
                    #{<<"role">> => <<"system">>, <<"content">> => <<"Be concise">>},
                    #{<<"role">> => <<"user">>, <<"content">> => <<"Ping">>}
                ]
            }
        }),
        AnRes = maps:get(<<"result">>, AnResp),
        ?assertEqual(<<"Hello from Anthropic">>, maps:get(<<"response">>, AnRes)),
        ?assertEqual(<<"anthropic">>, maps:get(<<"provider">>, AnRes)),
        ?assertEqual(17, maps:get(<<"total_tokens">>, maps:get(<<"usage">>, AnRes))),

        %% Verify Anthropic request headers and system extraction
        receive
            {multi_req, <<"POST">>, <<"/api/chat">>, _, _} -> ok
        after 2000 -> error(missing_ollama_req)
        end,
        receive
            {multi_req, <<"POST">>, <<"/v1/messages">>, AnHdrs, AnBody} ->
                ?assertEqual(<<"sk-ant-key-99">>, maps:get(<<"x-api-key">>, AnHdrs)),
                ?assertEqual(<<"2023-06-01">>, maps:get(<<"anthropic-version">>, AnHdrs)),
                {ok, AnDecoded} = workerd_rpc_config:json_decode(AnBody),
                ?assertEqual(<<"Be concise">>, maps:get(<<"system">>, AnDecoded)),
                ?assertEqual(1, length(maps:get(<<"messages">>, AnDecoded)))
        after 2000 -> error(missing_anthropic_req)
        end,

        %% 3) Unconfigured model rejected with 412 downstream_not_configured when no BINDING_AI_BASE_URL!
        {412, UnconfResp} = http_json(post, Port, "/rpc/v1/native/ai/run", #{
            <<"model">> => <<"@cf/unknown/unmapped-model">>,
            <<"inputs">> => #{<<"prompt">> => <<"Should fail">>}
        }),
        ?assertEqual(false, maps:get(<<"ok">>, UnconfResp)),
        ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, UnconfResp)))
    after
        MockPid ! stop,
        clear_ai_env()
    end.

%%%===================================================================
%%% 4. AI Gateway Logs & Downstream Errors
%%%===================================================================

test_gateway_logs_and_errors(#{http_port := Port}) ->
    clear_ai_env(),
    {MockPid, MockPort} = start_mock_ai_server(fun(_Method, _Path, _Headers, Body) ->
        {ok, Req} = workerd_rpc_config:json_decode(Body),
        case maps:get(<<"model">>, Req, <<>>) of
            <<"fail-model">> ->
                {502, <<"{\"error\":\"upstream_overloaded\"}">>};
            M ->
                {200, workerd_rpc_config:json_encode(#{
                    <<"model">> => M,
                    <<"choices">> => [#{<<"message">> => #{<<"content">> => <<"Logged ok">>}}]
                })}
        end
    end),
    try
        BaseUrl = lists:flatten(io_lib:format("http://127.0.0.1:~p/v1", [MockPort])),
        true = os:putenv("BINDING_AI_BASE_URL", BaseUrl),

        %% Run with gateway option -> creates log entry
        {200, _} = http_json(post, Port, "/rpc/v1/native/ai/run", #{
            <<"model">> => <<"gpt-4o-mini">>,
            <<"inputs">> => #{<<"prompt">> => <<"Track me">>},
            <<"options">> => #{<<"gateway">> => #{<<"id">> => <<"prod-gw">>, <<"metadata">> => #{<<"env">> => <<"test">>}}}
        }),

        {200, ListResp} = http_json(post, Port, "/rpc/v1/native/ai/gateway_log", #{
            <<"action">> => <<"list">>,
            <<"gateway_id">> => <<"prod-gw">>
        }),
        Logs = maps:get(<<"logs">>, maps:get(<<"result">>, ListResp)),
        ?assert(length(Logs) >= 1),
        [FirstLog | _] = Logs,
        LogId = maps:get(<<"id">>, FirstLog),

        %% Patch log feedback
        {200, PatchResp} = http_json(post, Port, "/rpc/v1/native/ai/gateway_log", #{
            <<"action">> => <<"patch">>,
            <<"gateway_id">> => <<"prod-gw">>,
            <<"log_id">> => LogId,
            <<"data">> => #{<<"feedback">> => 1, <<"score">> => 0.95}
        }),
        ?assertEqual(1, maps:get(<<"feedback">>, maps:get(<<"result">>, PatchResp))),

        %% Get patched log
        {200, GetResp} = http_json(post, Port, "/rpc/v1/native/ai/gateway_log", #{
            <<"action">> => <<"get">>,
            <<"gateway_id">> => <<"prod-gw">>,
            <<"log_id">> => LogId
        }),
        ?assertEqual(0.95, maps:get(<<"score">>, maps:get(<<"result">>, GetResp))),

        %% Downstream 502 error
        {400, ErrResp} = http_json(post, Port, "/rpc/v1/native/ai/run", #{
            <<"model">> => <<"fail-model">>,
            <<"inputs">> => #{<<"prompt">> => <<"boom">>}
        }),
        ?assertEqual(false, maps:get(<<"ok">>, ErrResp)),
        ?assertEqual(<<"downstream_error">>, maps:get(<<"code">>, maps:get(<<"error">>, ErrResp)))
    after
        MockPid ! stop,
        clear_ai_env()
    end.

%%%===================================================================
%%% 5. Feature Toggle (403 binding_disabled)
%%%===================================================================

test_disabled_403(#{http_port := Port}) ->
    clear_ai_env(),
    try
        true = os:putenv("BINDING_AI_ENABLED", "false"),
        {403, Resp} = http_json(post, Port, "/rpc/v1/native/ai/run", #{
            <<"model">> => <<"@cf/meta/llama-3.1-8b-instruct">>,
            <<"inputs">> => #{<<"prompt">> => <<"blocked">>}
        }),
        ?assertEqual(false, maps:get(<<"ok">>, Resp)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, Resp)))
    after
        clear_ai_env()
    end.

%%%===================================================================
%%% Test Helpers & Local Mock HTTP Server
%%%===================================================================

clear_ai_env() ->
    _ = os:unsetenv("BINDING_AI_ENABLED"),
    _ = os:unsetenv("BINDING_AI_BASE_URL"),
    _ = os:unsetenv("BINDING_AI_API_KEY"),
    _ = os:unsetenv("BINDING_AI_PROVIDER"),
    _ = os:unsetenv("BINDING_AI_MODELS_JSON"),
    _ = os:unsetenv("BINDING_AI_TIMEOUT_MS"),
    _ = os:unsetenv("BINDINGS_CONFIG_JSON"),
    ok.

http_json(post, Port, Path, BodyMap) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    BodyBin = workerd_rpc_config:json_encode(BodyMap),
    {ok, {{_, Status, _}, _, RespBody}} =
        httpc:request(post, {Url, [], "application/json", BodyBin}, [{timeout, 5000}], [{body_format, binary}]),
    {ok, Decoded} = workerd_rpc_config:json_decode(RespBody),
    {Status, Decoded}.

start_mock_ai_server(Handler) ->
    {ok, LSock} = gen_tcp:listen(0, [binary, {packet, raw}, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(LSock),
    Pid = spawn(fun() -> mock_accept_loop(LSock, Handler) end),
    {Pid, Port}.

mock_accept_loop(LSock, Handler) ->
    receive
        stop ->
            gen_tcp:close(LSock)
    after 0 ->
        case gen_tcp:accept(LSock, 100) of
            {ok, Sock} ->
                spawn(fun() -> handle_mock_conn(Sock, Handler) end),
                mock_accept_loop(LSock, Handler);
            {error, timeout} ->
                mock_accept_loop(LSock, Handler);
            {error, _} ->
                ok
        end
    end.

handle_mock_conn(Sock, Handler) ->
    try
        case read_http_request(Sock, <<>>) of
            {ok, Method, Path, Headers, Body} ->
                {Status, RespBody} = Handler(Method, Path, Headers, Body),
                Resp = io_lib:format(
                    "HTTP/1.1 ~p OK\r\nContent-Type: application/json\r\nContent-Length: ~p\r\nConnection: close\r\n\r\n",
                    [Status, byte_size(RespBody)]
                ),
                _ = gen_tcp:send(Sock, [Resp, RespBody]);
            _ ->
                ok
        end
    after
        gen_tcp:close(Sock)
    end.

read_http_request(Sock, Acc) ->
    case binary:split(Acc, <<"\r\n\r\n">>) of
        [HeaderBlock, Rest] ->
            [ReqLine | HeaderLines] = binary:split(HeaderBlock, <<"\r\n">>, [global]),
            [Method, Path | _] = binary:split(ReqLine, <<" ">>, [global]),
            Headers = parse_headers(HeaderLines, #{}),
            ContentLen = workerd_rpc_config:to_integer(maps:get(<<"content-length">>, Headers, <<"0">>), 0),
            Body = read_exact(Sock, Rest, ContentLen),
            {ok, Method, Path, Headers, Body};
        _ ->
            case gen_tcp:recv(Sock, 0, 2000) of
                {ok, Chunk} -> read_http_request(Sock, <<Acc/binary, Chunk/binary>>);
                Error -> Error
            end
    end.

read_exact(_Sock, Buf, Len) when byte_size(Buf) >= Len ->
    binary:part(Buf, 0, Len);
read_exact(Sock, Buf, Len) ->
    case gen_tcp:recv(Sock, 0, 2000) of
        {ok, Chunk} -> read_exact(Sock, <<Buf/binary, Chunk/binary>>, Len);
        _ -> Buf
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
