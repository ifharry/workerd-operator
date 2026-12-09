-module(workerd_binding_ai).
-behaviour(workerd_native_binding).

%% Cloudflare Workers AI native binding plugin ([ai], type: "ai").
%%
%% Real downstream connector (zero fake/toy local inference):
%% Reads downstream configuration from:
%%   - BINDING_AI_MODELS_JSON (JSON map: model_id -> {provider, endpoint, model, api_key/apiKey, headers})
%%   - BINDING_AI_BASE_URL + BINDING_AI_API_KEY (+ optional BINDING_AI_PROVIDER)
%%   - BINDINGS_CONFIG_JSON -> "ai" -> {baseUrl, apiKey, provider, models}
%%
%% Supports OpenAI-compatible (OpenAI, vLLM, LiteLLM), Ollama, and Anthropic endpoints.
%% Rejects unconfigured downstream or unconfigured model with
%% {error, <<"downstream_not_configured">>, <<"...">>} (HTTP 412).

-export([
    info/0,
    init/1,
    handle_rpc/3,
    stats/0
]).

-define(GATEWAY_TAB, workerd_binding_ai_gateway_logs).
-define(METRICS_TAB, workerd_binding_ai_metrics).
-define(DEFAULT_TIMEOUT_MS, 25000).
-define(DEFAULT_ANTHROPIC_VERSION, <<"2023-06-01">>).
-define(DOWNSTREAM_HINT,
    <<"Configure bindings.ai.models (BINDING_AI_MODELS_JSON) or bindings.ai.baseUrl + apiKeySecretRef (BINDING_AI_BASE_URL / BINDING_AI_API_KEY) for OpenAI, Ollama, vLLM, Anthropic, or LiteLLM">>).

%%%===================================================================
%%% workerd_native_binding callbacks
%%%===================================================================

info() ->
    Cfg = load_config(#{}),
    #{
        key => <<"ai">>,
        name => <<"AI">>,
        wrangler_types => [<<"ai">>],
        category => <<"AI & ML">>,
        description => <<"Run machine learning models (LLMs, embeddings, image generation) via configured OpenAI-compatible, Ollama, vLLM, Anthropic, or LiteLLM downstream endpoints">>,
        toml_block => <<"[ai]">>,
        docs_url => <<"https://developers.cloudflare.com/workers-ai/get-started/workers-wrangler/">>,
        default_enabled => true,
        backend => <<"downstream_http">>,
        methods => [<<"run">>, <<"models">>, <<"gateway_log">>],
        requires_downstream => true,
        downstream_configured => is_configured(Cfg),
        downstream_provider => detect_provider_label(Cfg),
        downstream_hint => ?DOWNSTREAM_HINT
    }.

init(_Config) ->
    ensure_tables(),
    ok.

stats() ->
    ensure_tables(),
    Cfg = load_config(#{}),
    Models = maps:get(models, Cfg),
    ReqCount = case ets:lookup(?METRICS_TAB, requests) of
        [{requests, N}] -> N;
        [] -> 0
    end,
    LogCount = ets:info(?GATEWAY_TAB, size),
    #{
        <<"resource_count">> => map_size(Models),
        <<"request_count">> => ReqCount,
        <<"gateway_log_count">> => LogCount,
        <<"requires_downstream">> => true,
        <<"downstream_configured">> => is_configured(Cfg),
        <<"downstream_provider">> => detect_provider_label(Cfg),
        <<"downstream_hint">> => ?DOWNSTREAM_HINT
    }.

handle_rpc(<<"run">>, Payload, Meta) ->
    ensure_tables(),
    Cfg = load_config(Meta),
    case is_configured(Cfg) of
        false ->
            unconfigured_error(<<>>);
        true ->
            handle_run(Payload, Meta, Cfg)
    end;

handle_rpc(<<"models">>, Payload, Meta) ->
    ensure_tables(),
    Cfg = load_config(Meta),
    case is_configured(Cfg) of
        false ->
            unconfigured_error(<<>>);
        true ->
            handle_models(Payload, Cfg)
    end;

handle_rpc(<<"gateway_log">>, Payload, Meta) ->
    ensure_tables(),
    Cfg = load_config(Meta),
    case is_configured(Cfg) of
        false ->
            unconfigured_error(<<>>);
        true ->
            handle_gateway_log(Payload)
    end;

handle_rpc(Op, _Payload, _Meta) ->
    {error, <<"unsupported_op">>, <<"AI binding does not support op '", Op/binary, "'">>}.

%%%===================================================================
%%% Op: run
%%%===================================================================

handle_run(Payload, _Meta, Cfg) ->
    Model = trim_bin(maps:get(<<"model">>, Payload, <<>>)),
    case Model of
        <<>> ->
            {error, <<"invalid_request">>, <<"AI.run requires a non-empty 'model' string">>};
        _ ->
            case resolve_model_route(Model, Cfg) of
                {error, Code, Msg} ->
                    {error, Code, Msg};
                {ok, Route} ->
                    Inputs = extract_inputs(Payload),
                    Options = workerd_rpc_config:ensure_map(maps:get(<<"options">>, Payload, #{})),
                    _ = ets:update_counter(?METRICS_TAB, requests, {2, 1}, {requests, 0}),
                    StartMs = erlang:monotonic_time(millisecond),
                    Result = dispatch_downstream_run(Model, Inputs, Options, Route),
                    DurationMs = max(0, erlang:monotonic_time(millisecond) - StartMs),
                    maybe_record_gateway_log(Model, Inputs, Options, Route, Result, DurationMs),
                    Result
            end
    end.

extract_inputs(Payload) ->
    case maps:get(<<"inputs">>, Payload, undefined) of
        M when is_map(M), map_size(M) > 0 ->
            M;
        _ ->
            maps:without([<<"model">>, <<"inputs">>, <<"options">>, <<"worker">>, <<"namespace">>, <<"binding_name">>], Payload)
    end.

resolve_model_route(RequestedModel, #{models := Models, base_url := BaseUrl, api_key := GlobalKey, provider := GlobalProv, timeout_ms := GlobalTimeout}) ->
    Lookup = case maps:find(RequestedModel, Models) of
        {ok, Entry} -> {found, Entry};
        error ->
            case maps:find(<<"*">>, Models) of
                {ok, Wild} -> {found, Wild};
                error ->
                    case maps:find(<<"default">>, Models) of
                        {ok, Def} -> {found, Def};
                        error -> not_found
                    end
            end
    end,
    case Lookup of
        {found, EntryMap} when is_map(EntryMap) ->
            Endpoint = first_non_empty_bin([
                pick_bin(EntryMap, [<<"endpoint">>, <<"base_url">>, <<"baseUrl">>, <<"url">>]),
                BaseUrl
            ]),
            case Endpoint of
                <<>> ->
                    unconfigured_error(RequestedModel);
                _ ->
                    Provider = normalize_provider(first_non_empty_bin([
                        pick_bin(EntryMap, [<<"provider">>]),
                        GlobalProv,
                        infer_provider_from_url(Endpoint)
                    ])),
                    TargetModel = first_non_empty_bin([
                        pick_bin(EntryMap, [<<"model">>, <<"target_model">>, <<"targetModel">>]),
                        RequestedModel
                    ]),
                    ApiKey = first_non_empty_bin([
                        pick_bin(EntryMap, [<<"api_key">>, <<"apiKey">>, <<"token">>]),
                        GlobalKey
                    ]),
                    ExtraHeaders = workerd_rpc_config:ensure_map(maps:get(<<"headers">>, EntryMap, #{})),
                    TimeoutMs = workerd_rpc_config:to_integer(
                        maps:get(<<"timeout_ms">>, EntryMap, maps:get(<<"timeoutMs">>, EntryMap, GlobalTimeout)),
                        GlobalTimeout
                    ),
                    AnthropicVersion = first_non_empty_bin([
                        pick_bin(EntryMap, [<<"anthropic_version">>, <<"anthropicVersion">>]),
                        ?DEFAULT_ANTHROPIC_VERSION
                    ]),
                    {ok, #{
                        provider => Provider,
                        endpoint => trim_trailing_slash(Endpoint),
                        target_model => TargetModel,
                        api_key => ApiKey,
                        headers => ExtraHeaders,
                        timeout_ms => max(500, TimeoutMs),
                        anthropic_version => AnthropicVersion
                    }}
            end;
        _ ->
            case BaseUrl of
                <<>> ->
                    unconfigured_error(RequestedModel);
                _ ->
                    Provider = normalize_provider(first_non_empty_bin([
                        GlobalProv,
                        infer_provider_from_url(BaseUrl)
                    ])),
                    {ok, #{
                        provider => Provider,
                        endpoint => trim_trailing_slash(BaseUrl),
                        target_model => RequestedModel,
                        api_key => GlobalKey,
                        headers => #{},
                        timeout_ms => max(500, GlobalTimeout),
                        anthropic_version => ?DEFAULT_ANTHROPIC_VERSION
                    }}
            end
    end.

dispatch_downstream_run(RequestedModel, Inputs, Options, #{provider := <<"ollama">>} = Route) ->
    Task = detect_task(RequestedModel, Inputs, Options),
    case Task of
        embeddings ->
            run_ollama_embeddings(RequestedModel, Inputs, Route);
        _ ->
            run_ollama_chat(RequestedModel, Inputs, Route)
    end;

dispatch_downstream_run(RequestedModel, Inputs, Options, #{provider := <<"anthropic">>} = Route) ->
    Task = detect_task(RequestedModel, Inputs, Options),
    case Task of
        embeddings ->
            {error, <<"unsupported_task">>, <<"Anthropic downstream provider does not support embeddings; map embedding models to an OpenAI/vLLM/Ollama endpoint in BINDING_AI_MODELS_JSON">>};
        _ ->
            run_anthropic_messages(RequestedModel, Inputs, Route)
    end;

dispatch_downstream_run(RequestedModel, Inputs, Options, Route) ->
    %% OpenAI, vLLM, LiteLLM, or any OpenAI-compatible downstream endpoint
    Task = detect_task(RequestedModel, Inputs, Options),
    case Task of
        embeddings ->
            run_openai_embeddings(RequestedModel, Inputs, Route);
        image_generation ->
            run_openai_images(RequestedModel, Inputs, Route);
        completions ->
            run_openai_completions(RequestedModel, Inputs, Route);
        chat ->
            run_openai_chat(RequestedModel, Inputs, Route)
    end.

%%%===================================================================
%%% OpenAI / vLLM / LiteLLM Downstream Connectors
%%%===================================================================

run_openai_chat(RequestedModel, Inputs, #{endpoint := Endpoint, target_model := TargetModel, provider := Provider} = Route) ->
    Url = openai_url(Endpoint, <<"/chat/completions">>),
    Messages = build_chat_messages(Inputs),
    case Messages of
        [] ->
            {error, <<"invalid_request">>, <<"AI.run chat requires 'messages' or 'prompt' in inputs">>};
        _ ->
            Body0 = #{
                <<"model">> => TargetModel,
                <<"messages">> => Messages,
                <<"stream">> => false
            },
            Body = copy_optional_fields(Inputs, Body0, [
                <<"temperature">>, <<"max_tokens">>, <<"top_p">>,
                <<"frequency_penalty">>, <<"presence_penalty">>,
                <<"stop">>, <<"seed">>, <<"tools">>, <<"tool_choice">>,
                <<"response_format">>, <<"n">>
            ]),
            Headers = openai_headers(Route),
            case http_post_json(Url, Headers, Body, Route) of
                {ok, Resp} when is_map(Resp) ->
                    normalize_openai_chat_response(RequestedModel, TargetModel, Provider, Resp);
                {ok, Other} ->
                    {ok, #{<<"response">> => workerd_rpc_config:to_binary(Other), <<"model">> => RequestedModel, <<"provider">> => Provider}};
                {error, Code, Msg} ->
                    {error, Code, Msg}
            end
    end.

run_openai_completions(RequestedModel, Inputs, #{endpoint := Endpoint, target_model := TargetModel, provider := Provider} = Route) ->
    Url = openai_url(Endpoint, <<"/completions">>),
    Prompt = maps:get(<<"prompt">>, Inputs, <<>>),
    Body0 = #{
        <<"model">> => TargetModel,
        <<"prompt">> => Prompt,
        <<"stream">> => false
    },
    Body = copy_optional_fields(Inputs, Body0, [
        <<"temperature">>, <<"max_tokens">>, <<"top_p">>,
        <<"frequency_penalty">>, <<"presence_penalty">>, <<"stop">>, <<"seed">>
    ]),
    Headers = openai_headers(Route),
    case http_post_json(Url, Headers, Body, Route) of
        {ok, Resp} when is_map(Resp) ->
            Choices = maps:get(<<"choices">>, Resp, []),
            Text = case Choices of
                [First | _] when is_map(First) ->
                    workerd_rpc_config:to_binary(maps:get(<<"text">>, First, <<>>));
                _ ->
                    <<>>
            end,
            Usage = normalize_usage(maps:get(<<"usage">>, Resp, #{})),
            {ok, #{
                <<"response">> => Text,
                <<"usage">> => Usage,
                <<"model">> => RequestedModel,
                <<"downstream_model">> => maps:get(<<"model">>, Resp, TargetModel),
                <<"provider">> => Provider
            }};
        {error, Code, Msg} ->
            {error, Code, Msg}
    end.

run_openai_embeddings(RequestedModel, Inputs, #{endpoint := Endpoint, target_model := TargetModel, provider := Provider} = Route) ->
    Url = openai_url(Endpoint, <<"/embeddings">>),
    RawInput = maps:get(<<"text">>, Inputs, maps:get(<<"input">>, Inputs, undefined)),
    case normalize_embedding_input(RawInput) of
        {error, Msg} ->
            {error, <<"invalid_request">>, Msg};
        {ok, InputVal} ->
            Body0 = #{
                <<"model">> => TargetModel,
                <<"input">> => InputVal
            },
            Body = copy_optional_fields(Inputs, Body0, [<<"dimensions">>, <<"encoding_format">>]),
            Headers = openai_headers(Route),
            case http_post_json(Url, Headers, Body, Route) of
                {ok, Resp} when is_map(Resp) ->
                    RawData = maps:get(<<"data">>, Resp, []),
                    Sorted = lists:sort(
                        fun(A, B) -> maps:get(<<"index">>, A, 0) =< maps:get(<<"index">>, B, 0) end,
                        [Item || Item <- RawData, is_map(Item)]
                    ),
                    Vectors = [maps:get(<<"embedding">>, Item, []) || Item <- Sorted],
                    Shape = embedding_shape(Vectors),
                    Usage = normalize_usage(maps:get(<<"usage">>, Resp, #{})),
                    {ok, #{
                        <<"shape">> => Shape,
                        <<"data">> => Vectors,
                        <<"usage">> => Usage,
                        <<"model">> => RequestedModel,
                        <<"downstream_model">> => maps:get(<<"model">>, Resp, TargetModel),
                        <<"provider">> => Provider
                    }};
                {error, Code, Msg} ->
                    {error, Code, Msg}
            end
    end.

run_openai_images(RequestedModel, Inputs, #{endpoint := Endpoint, target_model := TargetModel, provider := Provider} = Route) ->
    Url = openai_url(Endpoint, <<"/images/generations">>),
    Prompt = trim_bin(maps:get(<<"prompt">>, Inputs, <<>>)),
    case Prompt of
        <<>> ->
            {error, <<"invalid_request">>, <<"Image generation requires a non-empty 'prompt'">>};
        _ ->
            Body0 = #{
                <<"model">> => TargetModel,
                <<"prompt">> => Prompt
            },
            Body = copy_optional_fields(Inputs, Body0, [<<"size">>, <<"n">>, <<"quality">>, <<"response_format">>, <<"style">>]),
            Headers = openai_headers(Route),
            case http_post_json(Url, Headers, Body, Route) of
                {ok, Resp} when is_map(Resp) ->
                    Data = maps:get(<<"data">>, Resp, []),
                    First = case Data of
                        [H | _] when is_map(H) -> H;
                        _ -> #{}
                    end,
                    Base = #{
                        <<"model">> => RequestedModel,
                        <<"downstream_model">> => TargetModel,
                        <<"provider">> => Provider,
                        <<"data">> => Data
                    },
                    Base1 = case maps:find(<<"b64_json">>, First) of
                        {ok, B64} -> Base#{<<"image">> => B64};
                        error -> Base
                    end,
                    Base2 = case maps:find(<<"url">>, First) of
                        {ok, ImgUrl} -> Base1#{<<"url">> => ImgUrl};
                        error -> Base1
                    end,
                    {ok, Base2};
                {error, Code, Msg} ->
                    {error, Code, Msg}
            end
    end.

normalize_openai_chat_response(RequestedModel, TargetModel, Provider, Resp) ->
    Choices = maps:get(<<"choices">>, Resp, []),
    {Content, ToolCalls} = case Choices of
        [First | _] when is_map(First) ->
            Msg = workerd_rpc_config:ensure_map(maps:get(<<"message">>, First, #{})),
            C = case maps:get(<<"content">>, Msg, maps:get(<<"text">>, First, <<>>)) of
                null -> <<>>;
                undefined -> <<>>;
                Val -> workerd_rpc_config:to_binary(Val)
            end,
            TC = maps:get(<<"tool_calls">>, Msg, undefined),
            {C, TC};
        _ ->
            {<<>>, undefined}
    end,
    Usage = normalize_usage(maps:get(<<"usage">>, Resp, #{})),
    Out0 = #{
        <<"response">> => Content,
        <<"usage">> => Usage,
        <<"model">> => RequestedModel,
        <<"downstream_model">> => maps:get(<<"model">>, Resp, TargetModel),
        <<"provider">> => Provider
    },
    Out = case ToolCalls of
        L when is_list(L), L =/= [] -> Out0#{<<"tool_calls">> => L};
        _ -> Out0
    end,
    {ok, Out}.

%%%===================================================================
%%% Ollama Downstream Connector
%%%===================================================================

run_ollama_chat(RequestedModel, Inputs, #{endpoint := Endpoint, target_model := TargetModel} = Route) ->
    Url = ollama_url(Endpoint, <<"/api/chat">>),
    Messages = build_chat_messages(Inputs),
    case Messages of
        [] ->
            {error, <<"invalid_request">>, <<"AI.run chat requires 'messages' or 'prompt' in inputs">>};
        _ ->
            OllamaOpts = copy_optional_fields(Inputs, #{}, [<<"temperature">>, <<"top_p">>, <<"top_k">>, <<"seed">>, <<"num_predict">>]),
            OllamaOpts1 = case maps:find(<<"max_tokens">>, Inputs) of
                {ok, MaxTok} -> OllamaOpts#{<<"num_predict">> => MaxTok};
                error -> OllamaOpts
            end,
            Body0 = #{
                <<"model">> => TargetModel,
                <<"messages">> => Messages,
                <<"stream">> => false
            },
            Body = case map_size(OllamaOpts1) > 0 of
                true -> Body0#{<<"options">> => OllamaOpts1};
                false -> Body0
            end,
            Headers = openai_headers(Route),
            case http_post_json(Url, Headers, Body, Route) of
                {ok, Resp} when is_map(Resp) ->
                    Msg = workerd_rpc_config:ensure_map(maps:get(<<"message">>, Resp, #{})),
                    Content = workerd_rpc_config:to_binary(maps:get(<<"content">>, Msg, maps:get(<<"response">>, Resp, <<>>))),
                    PromptTok = workerd_rpc_config:to_integer(maps:get(<<"prompt_eval_count">>, Resp, 0), 0),
                    CompTok = workerd_rpc_config:to_integer(maps:get(<<"eval_count">>, Resp, 0), 0),
                    {ok, #{
                        <<"response">> => Content,
                        <<"usage">> => #{
                            <<"prompt_tokens">> => PromptTok,
                            <<"completion_tokens">> => CompTok,
                            <<"total_tokens">> => PromptTok + CompTok
                        },
                        <<"model">> => RequestedModel,
                        <<"downstream_model">> => maps:get(<<"model">>, Resp, TargetModel),
                        <<"provider">> => <<"ollama">>
                    }};
                {error, Code, Msg} ->
                    {error, Code, Msg}
            end
    end.

run_ollama_embeddings(RequestedModel, Inputs, #{endpoint := Endpoint, target_model := TargetModel} = Route) ->
    RawInput = maps:get(<<"text">>, Inputs, maps:get(<<"input">>, Inputs, undefined)),
    case normalize_embedding_input(RawInput) of
        {error, Msg} ->
            {error, <<"invalid_request">>, Msg};
        {ok, InputVal} ->
            Url = ollama_url(Endpoint, <<"/api/embed">>),
            Body = #{<<"model">> => TargetModel, <<"input">> => InputVal},
            Headers = openai_headers(Route),
            case http_post_json(Url, Headers, Body, Route) of
                {ok, Resp} when is_map(Resp) ->
                    Vectors = case maps:get(<<"embeddings">>, Resp, undefined) of
                        L when is_list(L) -> L;
                        _ ->
                            case maps:get(<<"embedding">>, Resp, undefined) of
                                V when is_list(V) -> [V];
                                _ -> []
                            end
                    end,
                    {ok, #{
                        <<"shape">> => embedding_shape(Vectors),
                        <<"data">> => Vectors,
                        <<"model">> => RequestedModel,
                        <<"downstream_model">> => maps:get(<<"model">>, Resp, TargetModel),
                        <<"provider">> => <<"ollama">>
                    }};
                {error, Code, Msg} ->
                    {error, Code, Msg}
            end
    end.

%%%===================================================================
%%% Anthropic Messages Downstream Connector
%%%===================================================================

run_anthropic_messages(RequestedModel, Inputs, #{endpoint := Endpoint, target_model := TargetModel, api_key := ApiKey, anthropic_version := AnthVer, headers := ExtraHdrs} = Route) ->
    Url = openai_url(Endpoint, <<"/messages">>),
    AllMessages = build_chat_messages(Inputs),
    case AllMessages of
        [] ->
            {error, <<"invalid_request">>, <<"AI.run chat requires 'messages' or 'prompt' in inputs">>};
        _ ->
            {SystemParts, ChatMsgs} = lists:partition(
                fun(M) -> maps:get(<<"role">>, M, <<>>) =:= <<"system">> end,
                AllMessages
            ),
            SystemText = iolist_to_binary(lists:join(<<"\n">>, [
                workerd_rpc_config:to_binary(maps:get(<<"content">>, M, <<>>)) || M <- SystemParts
            ])),
            MaxTokens = workerd_rpc_config:to_integer(maps:get(<<"max_tokens">>, Inputs, 1024), 1024),
            Body0 = #{
                <<"model">> => TargetModel,
                <<"max_tokens">> => MaxTokens,
                <<"messages">> => ChatMsgs
            },
            Body1 = case SystemText of
                <<>> -> Body0;
                _ -> Body0#{<<"system">> => SystemText}
            end,
            Body = copy_optional_fields(Inputs, Body1, [<<"temperature">>, <<"top_p">>, <<"top_k">>, <<"stop_sequences">>]),
            BaseHdrs0 = #{
                <<"anthropic-version">> => AnthVer
            },
            BaseHdrs = case ApiKey of
                <<>> -> BaseHdrs0;
                _ -> BaseHdrs0#{<<"x-api-key">> => ApiKey}
            end,
            Headers = map_to_http_headers(maps:merge(BaseHdrs, ExtraHdrs)),
            case http_post_json(Url, Headers, Body, Route) of
                {ok, Resp} when is_map(Resp) ->
                    ContentBlocks = maps:get(<<"content">>, Resp, []),
                    TextParts = [
                        workerd_rpc_config:to_binary(maps:get(<<"text">>, B, <<>>))
                        || B <- ContentBlocks, is_map(B), maps:get(<<"type">>, B, <<"text">>) =:= <<"text">>
                    ],
                    ResponseText = iolist_to_binary(TextParts),
                    RawUsage = workerd_rpc_config:ensure_map(maps:get(<<"usage">>, Resp, #{})),
                    InTok = workerd_rpc_config:to_integer(maps:get(<<"input_tokens">>, RawUsage, 0), 0),
                    OutTok = workerd_rpc_config:to_integer(maps:get(<<"output_tokens">>, RawUsage, 0), 0),
                    {ok, #{
                        <<"response">> => ResponseText,
                        <<"usage">> => #{
                            <<"prompt_tokens">> => InTok,
                            <<"completion_tokens">> => OutTok,
                            <<"total_tokens">> => InTok + OutTok
                        },
                        <<"model">> => RequestedModel,
                        <<"downstream_model">> => maps:get(<<"model">>, Resp, TargetModel),
                        <<"provider">> => <<"anthropic">>
                    }};
                {error, Code, Msg} ->
                    {error, Code, Msg}
            end
    end.

%%%===================================================================
%%% Op: models
%%%===================================================================

handle_models(Payload, #{models := ConfiguredModels, base_url := BaseUrl, api_key := ApiKey, provider := GlobalProv, timeout_ms := TimeoutMs}) ->
    LocalEntries = lists:map(
        fun({ModelId, Entry}) ->
            EntryMap = workerd_rpc_config:ensure_map(Entry),
            Endpoint = first_non_empty_bin([pick_bin(EntryMap, [<<"endpoint">>, <<"base_url">>, <<"baseUrl">>]), BaseUrl]),
            Prov = normalize_provider(first_non_empty_bin([pick_bin(EntryMap, [<<"provider">>]), GlobalProv, infer_provider_from_url(Endpoint)])),
            Target = first_non_empty_bin([pick_bin(EntryMap, [<<"model">>]), ModelId]),
            #{
                <<"id">> => ModelId,
                <<"name">> => ModelId,
                <<"downstream_model">> => Target,
                <<"provider">> => Prov,
                <<"source">> => <<"configured">>
            }
        end,
        lists:sort(maps:to_list(ConfiguredModels))
    ),
    RemoteResult = case BaseUrl of
        <<>> ->
            {ok, []};
        _ ->
            Prov = normalize_provider(first_non_empty_bin([GlobalProv, infer_provider_from_url(BaseUrl)])),
            fetch_remote_models(Prov, trim_trailing_slash(BaseUrl), ApiKey, TimeoutMs)
    end,
    case RemoteResult of
        {ok, RemoteEntries} ->
            Merged = merge_models(LocalEntries, RemoteEntries),
            Filtered = filter_models(Merged, Payload),
            {ok, #{
                <<"models">> => Filtered,
                <<"count">> => length(Filtered)
            }};
        {error, Code, Msg} ->
            case LocalEntries of
                [] ->
                    {error, Code, Msg};
                _ ->
                    Filtered = filter_models(LocalEntries, Payload),
                    {ok, #{
                        <<"models">> => Filtered,
                        <<"count">> => length(Filtered)
                    }}
            end
    end.

fetch_remote_models(<<"ollama">>, BaseUrl, ApiKey, TimeoutMs) ->
    Url = ollama_url(BaseUrl, <<"/api/tags">>),
    Route = #{api_key => ApiKey, headers => #{}, timeout_ms => TimeoutMs},
    case http_get_json(Url, openai_headers(Route), Route) of
        {ok, #{<<"models">> := List}} when is_list(List) ->
            Entries = [
                #{
                    <<"id">> => workerd_rpc_config:to_binary(maps:get(<<"name">>, M, <<>>)),
                    <<"name">> => workerd_rpc_config:to_binary(maps:get(<<"name">>, M, <<>>)),
                    <<"downstream_model">> => workerd_rpc_config:to_binary(maps:get(<<"name">>, M, <<>>)),
                    <<"provider">> => <<"ollama">>,
                    <<"source">> => <<"downstream">>
                }
                || M <- List, is_map(M)
            ],
            {ok, Entries};
        {ok, _} ->
            {ok, []};
        {error, Code, Msg} ->
            {error, Code, Msg}
    end;

fetch_remote_models(<<"anthropic">>, _BaseUrl, _ApiKey, _TimeoutMs) ->
    {ok, []};

fetch_remote_models(Provider, BaseUrl, ApiKey, TimeoutMs) ->
    Url = openai_url(BaseUrl, <<"/models">>),
    Route = #{api_key => ApiKey, headers => #{}, timeout_ms => TimeoutMs},
    case http_get_json(Url, openai_headers(Route), Route) of
        {ok, #{<<"data">> := List}} when is_list(List) ->
            Entries = [
                #{
                    <<"id">> => workerd_rpc_config:to_binary(maps:get(<<"id">>, M, <<>>)),
                    <<"name">> => workerd_rpc_config:to_binary(maps:get(<<"id">>, M, <<>>)),
                    <<"downstream_model">> => workerd_rpc_config:to_binary(maps:get(<<"id">>, M, <<>>)),
                    <<"provider">> => Provider,
                    <<"source">> => <<"downstream">>
                }
                || M <- List, is_map(M)
            ],
            {ok, Entries};
        {ok, _} ->
            {ok, []};
        {error, Code, Msg} ->
            {error, Code, Msg}
    end.

merge_models(Local, Remote) ->
    LocalIds = maps:from_list([{maps:get(<<"id">>, E), true} || E <- Local]),
    DedupRemote = [E || E <- Remote, not maps:is_key(maps:get(<<"id">>, E), LocalIds)],
    Local ++ DedupRemote.

filter_models(Models, Payload) ->
    Search = string:lowercase(trim_bin(maps:get(<<"search">>, Payload, <<>>))),
    case Search of
        <<>> ->
            Models;
        _ ->
            [M || M <- Models,
                  binary:match(string:lowercase(maps:get(<<"id">>, M, <<>>)), Search) =/= nomatch orelse
                  binary:match(string:lowercase(maps:get(<<"downstream_model">>, M, <<>>)), Search) =/= nomatch]
    end.

%%%===================================================================
%%% Op: gateway_log
%%%===================================================================

handle_gateway_log(Payload) ->
    Action = string:lowercase(trim_bin(maps:get(<<"action">>, Payload, <<"get">>))),
    GatewayId = trim_bin(maps:get(<<"gateway_id">>, Payload, maps:get(<<"gatewayId">>, Payload, <<"default">>))),
    LogId = trim_bin(maps:get(<<"log_id">>, Payload, maps:get(<<"id">>, Payload, <<>>))),
    case Action of
        <<"get">> ->
            case ets:lookup(?GATEWAY_TAB, {GatewayId, LogId}) of
                [{_, Entry}] ->
                    {ok, Entry};
                [] ->
                    {error, <<"not_found">>, <<"AI Gateway log '", LogId/binary, "' not found in gateway '", GatewayId/binary, "'">>}
            end;
        <<"patch">> ->
            case ets:lookup(?GATEWAY_TAB, {GatewayId, LogId}) of
                [{_, Existing}] ->
                    PatchData = workerd_rpc_config:ensure_map(maps:get(<<"data">>, Payload, #{})),
                    Updated = maps:merge(Existing, PatchData#{
                        <<"id">> => LogId,
                        <<"gateway_id">> => GatewayId,
                        <<"updated_at">> => workerd_rpc_config:iso8601_now()
                    }),
                    ets:insert(?GATEWAY_TAB, {{GatewayId, LogId}, Updated}),
                    {ok, Updated};
                [] ->
                    {error, <<"not_found">>, <<"AI Gateway log '", LogId/binary, "' not found in gateway '", GatewayId/binary, "'">>}
            end;
        <<"list">> ->
            Logs = [
                Entry || {{Gw, _}, Entry} <- ets:tab2list(?GATEWAY_TAB),
                GatewayId =:= <<>> orelse Gw =:= GatewayId
            ],
            {ok, #{<<"logs">> => Logs, <<"count">> => length(Logs)}};
        _ ->
            {error, <<"invalid_request">>, <<"Unsupported gateway_log action '", Action/binary, "'">>}
    end.

maybe_record_gateway_log(Model, Inputs, Options, #{provider := Provider, target_model := TargetModel}, Result, DurationMs) ->
    Gateway = maps:get(<<"gateway">>, Options, undefined),
    GatewayId = case Gateway of
        M when is_map(M) -> trim_bin(maps:get(<<"id">>, M, <<>>));
        B when is_binary(B) -> trim_bin(B);
        _ -> <<>>
    end,
    case GatewayId of
        <<>> ->
            ok;
        _ ->
            LogId = generate_log_id(),
            {Status, RespMeta} = case Result of
                {ok, Out} -> {<<"success">>, Out};
                {error, Code, Msg} -> {<<"error">>, #{<<"code">> => Code, <<"message">> => Msg}}
            end,
            Entry = #{
                <<"id">> => LogId,
                <<"gateway_id">> => GatewayId,
                <<"model">> => Model,
                <<"downstream_model">> => TargetModel,
                <<"provider">> => Provider,
                <<"status">> => Status,
                <<"duration_ms">> => DurationMs,
                <<"request_keys">> => maps:keys(Inputs),
                <<"response">> => RespMeta,
                <<"metadata">> => case Gateway of
                    GM when is_map(GM) -> workerd_rpc_config:ensure_map(maps:get(<<"metadata">>, GM, #{}));
                    _ -> #{}
                end,
                <<"created_at">> => workerd_rpc_config:iso8601_now()
            },
            ets:insert(?GATEWAY_TAB, {{GatewayId, LogId}, Entry}),
            ok
    end.

%%%===================================================================
%%% Config Loading & Downstream Detection
%%%===================================================================

load_config(Meta) ->
    MetaCfg = workerd_rpc_config:ensure_map(maps:get(<<"config">>, Meta, #{})),
    GlobalCfg = workerd_rpc_config:binding_config(<<"ai">>),
    MergedCfg = maps:merge(GlobalCfg, MetaCfg),

    BaseModels = workerd_rpc_config:ensure_map(maps:get(<<"models">>, MergedCfg, #{})),
    EnvModels = case get_env_bin("BINDING_AI_MODELS_JSON") of
        <<>> ->
            #{};
        RawJson ->
            case workerd_rpc_config:json_decode(RawJson) of
                {ok, Decoded} when is_map(Decoded) -> Decoded;
                _ -> #{}
            end
    end,
    Models = maps:merge(BaseModels, EnvModels),

    BaseUrl = first_non_empty_bin([
        get_env_bin("BINDING_AI_BASE_URL"),
        pick_bin(MergedCfg, [<<"baseUrl">>, <<"base_url">>, <<"endpoint">>])
    ]),
    ApiKey = first_non_empty_bin([
        get_env_bin("BINDING_AI_API_KEY"),
        pick_bin(MergedCfg, [<<"apiKey">>, <<"api_key">>])
    ]),
    Provider = first_non_empty_bin([
        get_env_bin("BINDING_AI_PROVIDER"),
        pick_bin(MergedCfg, [<<"provider">>])
    ]),
    TimeoutMs = workerd_rpc_config:to_integer(
        first_non_empty_bin([
            get_env_bin("BINDING_AI_TIMEOUT_MS"),
            pick_bin(MergedCfg, [<<"timeoutMs">>, <<"timeout_ms">>])
        ]),
        ?DEFAULT_TIMEOUT_MS
    ),
    #{
        models => Models,
        base_url => trim_trailing_slash(BaseUrl),
        api_key => ApiKey,
        provider => Provider,
        timeout_ms => max(500, TimeoutMs)
    }.

is_configured(#{models := Models, base_url := BaseUrl}) ->
    BaseUrl =/= <<>> orelse has_valid_model_endpoint(Models).

has_valid_model_endpoint(Models) when is_map(Models) ->
    lists:any(
        fun({_K, V}) ->
            is_map(V) andalso
            pick_bin(V, [<<"endpoint">>, <<"base_url">>, <<"baseUrl">>, <<"url">>]) =/= <<>>
        end,
        maps:to_list(Models)
    );
has_valid_model_endpoint(_) ->
    false.

detect_provider_label(#{provider := Prov, base_url := BaseUrl, models := Models}) ->
    case trim_bin(Prov) of
        <<>> ->
            case maps:values(Models) of
                [First | _] when is_map(First) ->
                    normalize_provider(first_non_empty_bin([
                        pick_bin(First, [<<"provider">>]),
                        infer_provider_from_url(pick_bin(First, [<<"endpoint">>, <<"base_url">>, <<"baseUrl">>]))
                    ]));
                _ ->
                    case BaseUrl of
                        <<>> -> <<"openai">>;
                        _ -> normalize_provider(infer_provider_from_url(BaseUrl))
                    end
            end;
        P ->
            normalize_provider(P)
    end.

unconfigured_error(<<>>) ->
    {error, <<"downstream_not_configured">>,
     <<"Workers AI downstream is not configured. ", (?DOWNSTREAM_HINT)/binary>>};
unconfigured_error(Model) ->
    {error, <<"downstream_not_configured">>,
     <<"Workers AI model '", Model/binary, "' is not configured and no fallback BINDING_AI_BASE_URL is set. ", (?DOWNSTREAM_HINT)/binary>>}.

%%%===================================================================
%%% Task & Payload Helpers
%%%===================================================================

detect_task(Model, Inputs, Options) ->
    Explicit = string:lowercase(trim_bin(
        first_non_empty_bin([
            pick_bin(Options, [<<"task">>, <<"mode">>]),
            pick_bin(Inputs, [<<"task">>, <<"mode">>])
        ])
    )),
    case Explicit of
        <<"embeddings">> -> embeddings;
        <<"embedding">> -> embeddings;
        <<"completions">> -> completions;
        <<"completion">> -> completions;
        <<"image">> -> image_generation;
        <<"image_generation">> -> image_generation;
        <<"chat">> -> chat;
        _ ->
            LowModel = string:lowercase(Model),
            HasMessages = maps:is_key(<<"messages">>, Inputs),
            HasPrompt = maps:is_key(<<"prompt">>, Inputs),
            HasText = maps:is_key(<<"text">>, Inputs) orelse maps:is_key(<<"input">>, Inputs),
            IsImageModel = matches_any(LowModel, [<<"stable-diffusion">>, <<"flux">>, <<"sdxl">>, <<"dall-e">>, <<"imagen">>]),
            IsEmbedModel = matches_any(LowModel, [<<"bge">>, <<"embed">>, <<"e5-">>, <<"gte-">>, <<"nomic-embed">>, <<"mxbai-embed">>]),
            IsRaw = maps:get(<<"raw">>, Inputs, false) =:= true,
            if
                HasMessages -> chat;
                IsImageModel andalso HasPrompt -> image_generation;
                IsEmbedModel andalso HasText -> embeddings;
                HasPrompt andalso IsRaw -> completions;
                HasPrompt -> chat;
                HasText -> embeddings;
                true -> chat
            end
    end.

build_chat_messages(Inputs) ->
    case maps:get(<<"messages">>, Inputs, undefined) of
        List when is_list(List), List =/= [] ->
            [normalize_message(M) || M <- List, is_map(M)];
        _ ->
            case maps:get(<<"prompt">>, Inputs, undefined) of
                undefined ->
                    [];
                null ->
                    [];
                Prompt ->
                    PromptBin = workerd_rpc_config:to_binary(Prompt),
                    UserMsg = #{<<"role">> => <<"user">>, <<"content">> => PromptBin},
                    case trim_bin(maps:get(<<"system">>, Inputs, <<>>)) of
                        <<>> -> [UserMsg];
                        Sys -> [#{<<"role">> => <<"system">>, <<"content">> => Sys}, UserMsg]
                    end
            end
    end.

normalize_message(M) ->
    Role = first_non_empty_bin([pick_bin(M, [<<"role">>]), <<"user">>]),
    Content = maps:get(<<"content">>, M, <<>>),
    NormContent = case Content of
        B when is_binary(B) -> B;
        L when is_list(L) -> L;
        Other -> workerd_rpc_config:to_binary(Other)
    end,
    #{<<"role">> => Role, <<"content">> => NormContent}.

normalize_embedding_input(undefined) ->
    {error, <<"AI.run embeddings requires 'text' or 'input' in inputs">>};
normalize_embedding_input(null) ->
    {error, <<"AI.run embeddings requires 'text' or 'input' in inputs">>};
normalize_embedding_input(Bin) when is_binary(Bin) ->
    case trim_bin(Bin) of
        <<>> -> {error, <<"AI.run embeddings 'text' must be non-empty">>};
        _ -> {ok, [Bin]}
    end;
normalize_embedding_input(List) when is_list(List) ->
    case List of
        [] -> {error, <<"AI.run embeddings 'text' array must be non-empty">>};
        _ -> {ok, [workerd_rpc_config:to_binary(Item) || Item <- List]}
    end;
normalize_embedding_input(Other) ->
    {ok, [workerd_rpc_config:to_binary(Other)]}.

embedding_shape([]) ->
    [0, 0];
embedding_shape([First | _] = Vectors) when is_list(First) ->
    [length(Vectors), length(First)];
embedding_shape(Vectors) ->
    [length(Vectors), 0].

normalize_usage(Raw) when is_map(Raw) ->
    PromptTok = workerd_rpc_config:to_integer(maps:get(<<"prompt_tokens">>, Raw, maps:get(<<"input_tokens">>, Raw, 0)), 0),
    CompTok = workerd_rpc_config:to_integer(maps:get(<<"completion_tokens">>, Raw, maps:get(<<"output_tokens">>, Raw, 0)), 0),
    TotalTok = workerd_rpc_config:to_integer(maps:get(<<"total_tokens">>, Raw, PromptTok + CompTok), PromptTok + CompTok),
    #{
        <<"prompt_tokens">> => PromptTok,
        <<"completion_tokens">> => CompTok,
        <<"total_tokens">> => TotalTok
    };
normalize_usage(_) ->
    #{<<"prompt_tokens">> => 0, <<"completion_tokens">> => 0, <<"total_tokens">> => 0}.

copy_optional_fields(Src, Dst, Keys) ->
    lists:foldl(
        fun(K, Acc) ->
            case maps:find(K, Src) of
                {ok, V} when V =/= undefined, V =/= null -> Acc#{K => V};
                _ -> Acc
            end
        end,
        Dst,
        Keys
    ).

%%%===================================================================
%%% HTTP / HTTPS Transport via httpc
%%%===================================================================

http_post_json(Url, Headers, BodyMap, #{timeout_ms := TimeoutMs}) ->
    ensure_http_apps(Url),
    BodyBin = workerd_rpc_config:json_encode(BodyMap),
    Req = {binary_to_list(Url), Headers, "application/json", BodyBin},
    HttpOpts = build_http_opts(Url, TimeoutMs),
    case httpc:request(post, Req, HttpOpts, [{body_format, binary}]) of
        {ok, {{_Vsn, Status, _Reason}, _RespHdrs, RespBody}} when Status >= 200, Status < 300 ->
            decode_downstream_json(RespBody);
        {ok, {{_Vsn, Status, _Reason}, _RespHdrs, RespBody}} ->
            Msg = iolist_to_binary(io_lib:format("Downstream AI endpoint ~s returned HTTP ~p: ~s", [Url, Status, truncate_bin(RespBody, 512)])),
            {error, <<"downstream_error">>, Msg};
        {error, Reason} ->
            Msg = iolist_to_binary(io_lib:format("Downstream AI request to ~s failed: ~p", [Url, Reason])),
            {error, <<"downstream_unreachable">>, Msg}
    end.

http_get_json(Url, Headers, #{timeout_ms := TimeoutMs}) ->
    ensure_http_apps(Url),
    Req = {binary_to_list(Url), Headers},
    HttpOpts = build_http_opts(Url, TimeoutMs),
    case httpc:request(get, Req, HttpOpts, [{body_format, binary}]) of
        {ok, {{_Vsn, Status, _Reason}, _RespHdrs, RespBody}} when Status >= 200, Status < 300 ->
            decode_downstream_json(RespBody);
        {ok, {{_Vsn, Status, _Reason}, _RespHdrs, RespBody}} ->
            Msg = iolist_to_binary(io_lib:format("Downstream AI endpoint ~s returned HTTP ~p: ~s", [Url, Status, truncate_bin(RespBody, 512)])),
            {error, <<"downstream_error">>, Msg};
        {error, Reason} ->
            Msg = iolist_to_binary(io_lib:format("Downstream AI request to ~s failed: ~p", [Url, Reason])),
            {error, <<"downstream_unreachable">>, Msg}
    end.

decode_downstream_json(<<>>) ->
    {ok, #{}};
decode_downstream_json(Body) ->
    case workerd_rpc_config:json_decode(Body) of
        {ok, Parsed} ->
            {ok, Parsed};
        {error, _} ->
            {error, <<"downstream_invalid_json">>, <<"Downstream AI endpoint returned invalid JSON">>}
    end.

ensure_http_apps(Url) ->
    _ = application:ensure_all_started(inets),
    case Url of
        <<"https://", _/binary>> ->
            _ = application:ensure_all_started(ssl),
            ok;
        _ ->
            ok
    end.

build_http_opts(Url, TimeoutMs) ->
    Base = [{timeout, TimeoutMs}, {connect_timeout, min(TimeoutMs, 5000)}],
    case Url of
        <<"https://", _/binary>> ->
            SslOpts = case try public_key:cacerts_get() catch _:_ -> [] end of
                [] -> [{verify, verify_none}];
                CaCerts -> [{verify, verify_peer}, {cacerts, CaCerts}]
            end,
            [{ssl, SslOpts} | Base];
        _ ->
            Base
    end.

openai_headers(#{api_key := ApiKey, headers := ExtraHdrs}) ->
    Base = case ApiKey of
        <<>> -> #{};
        _ -> #{<<"Authorization">> => <<"Bearer ", ApiKey/binary>>}
    end,
    map_to_http_headers(maps:merge(Base, ExtraHdrs)).

map_to_http_headers(Map) ->
    [
        {binary_to_list(workerd_rpc_config:to_binary(K)), binary_to_list(workerd_rpc_config:to_binary(V))}
        || {K, V} <- maps:to_list(Map)
    ].

%%%===================================================================
%%% URL & Misc Helpers
%%%===================================================================

openai_url(Endpoint, Suffix) ->
    Clean = trim_trailing_slash(Endpoint),
    case has_suffix(Clean, Suffix) of
        true ->
            Clean;
        false ->
            case has_suffix(Clean, <<"/v1">>) of
                true -> <<Clean/binary, Suffix/binary>>;
                false -> <<Clean/binary, "/v1", Suffix/binary>>
            end
    end.

ollama_url(Endpoint, Suffix) ->
    Clean = trim_trailing_slash(Endpoint),
    case has_suffix(Clean, Suffix) of
        true -> Clean;
        false -> <<Clean/binary, Suffix/binary>>
    end.

has_suffix(Bin, Suffix) ->
    BSize = byte_size(Bin),
    SSize = byte_size(Suffix),
    BSize >= SSize andalso binary:part(Bin, BSize - SSize, SSize) =:= Suffix.

normalize_provider(Raw) ->
    case string:lowercase(trim_bin(Raw)) of
        <<>> -> <<"openai">>;
        <<"openai-compatible">> -> <<"openai">>;
        <<"openai_compatible">> -> <<"openai">>;
        <<"vllm">> -> <<"vllm">>;
        <<"litellm">> -> <<"litellm">>;
        <<"ollama">> -> <<"ollama">>;
        <<"anthropic">> -> <<"anthropic">>;
        Other -> Other
    end.

infer_provider_from_url(Url) ->
    Low = string:lowercase(trim_bin(Url)),
    case binary:match(Low, <<"anthropic">>) of
        nomatch ->
            case binary:match(Low, [<<"11434">>, <<"ollama">>]) of
                nomatch -> <<"openai">>;
                _ -> <<"ollama">>
            end;
        _ ->
            <<"anthropic">>
    end.

matches_any(_Bin, []) ->
    false;
matches_any(Bin, [Needle | Rest]) ->
    case binary:match(Bin, Needle) of
        nomatch -> matches_any(Bin, Rest);
        _ -> true
    end.

ensure_tables() ->
    case ets:whereis(?GATEWAY_TAB) of
        undefined ->
            try ets:new(?GATEWAY_TAB, [named_table, public, set, {read_concurrency, true}])
            catch error:badarg -> ok
            end;
        _ ->
            ok
    end,
    case ets:whereis(?METRICS_TAB) of
        undefined ->
            try ets:new(?METRICS_TAB, [named_table, public, set, {write_concurrency, true}, {read_concurrency, true}])
            catch error:badarg -> ok
            end;
        _ ->
            ok
    end.

generate_log_id() ->
    Bytes = crypto:strong_rand_bytes(12),
    Hex = binary:encode_hex(Bytes, lowercase),
    <<"log_", Hex/binary>>.

get_env_bin(Key) ->
    case os:getenv(Key) of
        false -> <<>>;
        "" -> <<>>;
        Val -> list_to_binary(string:trim(Val))
    end.

pick_bin(_Map, []) ->
    <<>>;
pick_bin(Map, [K | Rest]) ->
    case maps:find(K, Map) of
        {ok, V} when V =/= undefined, V =/= null ->
            case trim_bin(workerd_rpc_config:to_binary(V)) of
                <<>> -> pick_bin(Map, Rest);
                Bin -> Bin
            end;
        _ ->
            pick_bin(Map, Rest)
    end.

first_non_empty_bin([]) ->
    <<>>;
first_non_empty_bin([H | Rest]) ->
    case trim_bin(H) of
        <<>> -> first_non_empty_bin(Rest);
        Bin -> Bin
    end.

trim_bin(B) when is_binary(B) ->
    string:trim(B);
trim_bin(Other) ->
    string:trim(workerd_rpc_config:to_binary(Other)).

trim_trailing_slash(Bin) ->
    string:trim(trim_bin(Bin), trailing, "/").

truncate_bin(Bin, Max) when byte_size(Bin) =< Max ->
    Bin;
truncate_bin(Bin, Max) ->
    Prefix = binary:part(Bin, 0, Max),
    <<Prefix/binary, "...">>.
