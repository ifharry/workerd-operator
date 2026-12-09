-module(workerd_native_binding).

%% Native Cloudflare Workers Binding plugin behaviour (docs/PROTOCOL.md §13.1
%% and docs/BINDINGS_MATRIX.md).
%%
%% Each Phase 6 native binding lives in its own disjoint module:
%%   rpc/src/bindings/workerd_binding_<key>.erl
%% implementing `-behaviour(workerd_native_binding).`
%%
%% Note: If init/1 creates an ETS table, create it with `public` access (e.g.
%% `[named_table, public, set, {read_concurrency, true}]`) because init/1 runs
%% in the long-lived `workerd_native_bindings` gen_server process while
%% handle_rpc/3 and handle_http/5 execute in fault-isolated worker processes.

-callback info() -> #{
    key := binary(),              %% Canonical key matching Helm bindings.<key>.enabled (e.g. <<"vectorize">>)
    name := binary(),             %% Official Cloudflare display name (e.g. <<"Vectorize">>)
    wrangler_types := [binary()], %% Metadata types handled (e.g. [<<"vectorize">>])
    category := binary(),         %% e.g. <<"AI & Data">>, <<"Media">>, <<"Security & Networking">>
    description := binary(),
    toml_block := binary(),       %% e.g. <<"[[vectorize]]">>
    docs_url := binary(),
    default_enabled := boolean(),
    methods := [binary()]         %% Supported Ops
}.

-callback handle_rpc(
    Op :: binary(),
    Payload :: map(),
    Meta :: map()
) ->
    {ok, term()} | {error, Code :: binary(), Message :: binary()}.

%% Optional callbacks:
-callback init(Config :: map()) -> ok | {error, term()}.

-callback handle_http(
    Method :: binary(),
    SubPath :: [binary()],
    Headers :: map(),
    Body :: binary(),
    Meta :: map()
) ->
    {reply, Status :: pos_integer(), Headers :: [{binary(), binary()}], Body :: binary()}.

-callback stats() -> map().

-optional_callbacks([init/1, handle_http/5, stats/0]).
