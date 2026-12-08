-module(workerd_rpc_binding).

-callback invoke(
    Method :: binary(),
    Args :: [term()],
    Config :: map(),
    Meta :: map()
) ->
    {ok, term()} | {error, Code :: binary(), Message :: binary()}.
