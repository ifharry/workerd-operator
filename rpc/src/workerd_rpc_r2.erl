-module(workerd_rpc_r2).
-behaviour(gen_server).

-export([
    start_link/0,
    bucket_create/1,
    bucket_delete/1,
    bucket_list/0,
    put_object/4,
    get_object/2,
    head_object/2,
    delete_object/2,
    delete_objects/2,
    list_objects/2,
    create_multipart_upload/3,
    upload_part/3,
    complete_multipart_upload/2,
    abort_multipart_upload/1
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-define(BUCKETS_TAB, workerd_rpc_r2_buckets).
-define(OBJECTS_TAB, workerd_rpc_r2_objects).
-define(UPLOADS_TAB, workerd_rpc_r2_uploads).

%%%===================================================================
%%% Public API
%%%===================================================================

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

bucket_create(Bucket) ->
    gen_server:call(?MODULE, {bucket_create, workerd_rpc_config:to_binary(Bucket)}).

bucket_delete(Bucket) ->
    gen_server:call(?MODULE, {bucket_delete, workerd_rpc_config:to_binary(Bucket)}).

bucket_list() ->
    All = [Meta || {_Name, Meta} <- ets:tab2list(?BUCKETS_TAB)],
    lists:sort(fun(A, B) -> maps:get(<<"name">>, A) =< maps:get(<<"name">>, B) end, All).

put_object(Bucket, Key, Body, Opts) when is_binary(Body), is_map(Opts) ->
    gen_server:call(?MODULE, {
        put_object,
        workerd_rpc_config:to_binary(Bucket),
        workerd_rpc_config:to_binary(Key),
        Body,
        Opts
    }).

get_object(Bucket, Key) ->
    case ets:lookup(?OBJECTS_TAB, {workerd_rpc_config:to_binary(Bucket), workerd_rpc_config:to_binary(Key)}) of
        [{_, Obj}] -> {ok, Obj};
        [] -> {error, not_found}
    end.

head_object(Bucket, Key) ->
    case get_object(Bucket, Key) of
        {ok, Obj} -> {ok, maps:remove(body, Obj)};
        Err -> Err
    end.

delete_object(Bucket, Key) ->
    delete_objects(Bucket, [Key]).

delete_objects(Bucket, Keys) when is_list(Keys) ->
    gen_server:call(?MODULE, {
        delete_objects,
        workerd_rpc_config:to_binary(Bucket),
        [workerd_rpc_config:to_binary(K) || K <- Keys]
    }).

list_objects(Bucket, Opts) when is_map(Opts) ->
    B = workerd_rpc_config:to_binary(Bucket),
    Prefix = workerd_rpc_config:to_binary(maps:get(<<"prefix">>, Opts, <<>>)),
    Delimiter = workerd_rpc_config:to_binary(maps:get(<<"delimiter">>, Opts, <<>>)),
    Cursor = workerd_rpc_config:to_binary(maps:get(<<"cursor">>, Opts, <<>>)),
    Limit = max(1, workerd_rpc_config:to_integer(maps:get(<<"limit">>, Opts, 1000), 1000)),
    PrefixLen = byte_size(Prefix),

    Matches = ets:match_object(?OBJECTS_TAB, {{B, '_'}, '_'}),
    Filtered = lists:sort(
        fun({K1, _}, {K2, _}) -> K1 =< K2 end,
        [
            {Key, format_object_meta(Obj)}
            || {{_, Key}, Obj} <- Matches,
            PrefixLen =:= 0 orelse (byte_size(Key) >= PrefixLen andalso binary:part(Key, 0, PrefixLen) =:= Prefix),
            Cursor =:= <<>> orelse Key > Cursor
        ]
    ),
    {Objects0, DelimPrefixesSet} = apply_delimiter(Filtered, PrefixLen, Delimiter),
    Truncated = length(Objects0) > Limit,
    Page = case Truncated of
        true -> lists:sublist(Objects0, Limit);
        false -> Objects0
    end,
    Base = #{
        <<"objects">> => [Meta || {_K, Meta} <- Page],
        <<"delimited_prefixes">> => lists:sort(DelimPrefixesSet),
        <<"truncated">> => Truncated
    },
    case Truncated of
        true ->
            {LastKey, _} = lists:last(Page),
            Base#{<<"cursor">> => LastKey};
        false ->
            Base
    end.

create_multipart_upload(Bucket, Key, Opts) when is_map(Opts) ->
    gen_server:call(?MODULE, {
        create_multipart,
        workerd_rpc_config:to_binary(Bucket),
        workerd_rpc_config:to_binary(Key),
        Opts
    }).

upload_part(UploadId, PartNumber, Body) when is_binary(Body) ->
    gen_server:call(?MODULE, {
        upload_part,
        workerd_rpc_config:to_binary(UploadId),
        workerd_rpc_config:to_integer(PartNumber, 1),
        Body
    }).

complete_multipart_upload(UploadId, PartSpecs) when is_list(PartSpecs) ->
    gen_server:call(?MODULE, {
        complete_multipart,
        workerd_rpc_config:to_binary(UploadId),
        PartSpecs
    }).

abort_multipart_upload(UploadId) ->
    gen_server:call(?MODULE, {abort_multipart, workerd_rpc_config:to_binary(UploadId)}).

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init([]) ->
    ets:new(?BUCKETS_TAB, [named_table, set, protected, {read_concurrency, true}]),
    ets:new(?OBJECTS_TAB, [named_table, ordered_set, protected, {read_concurrency, true}]),
    ets:new(?UPLOADS_TAB, [named_table, set, protected, {read_concurrency, true}]),
    {ok, #{}}.

handle_call({bucket_create, Bucket}, _From, State) ->
    ensure_bucket(Bucket),
    [{_, Meta}] = ets:lookup(?BUCKETS_TAB, Bucket),
    {reply, {ok, Meta}, State};

handle_call({bucket_delete, Bucket}, _From, State) ->
    ets:delete(?BUCKETS_TAB, Bucket),
    Items = ets:match_object(?OBJECTS_TAB, {{Bucket, '_'}, '_'}),
    lists:foreach(fun({K, _}) -> ets:delete(?OBJECTS_TAB, K) end, Items),
    {reply, ok, State};

handle_call({put_object, Bucket, Key, Body, Opts}, _From, State) ->
    ensure_bucket(Bucket),
    Obj = make_object(Key, Body, Opts),
    ets:insert(?OBJECTS_TAB, {{Bucket, Key}, Obj}),
    {reply, {ok, format_object_meta(Obj)}, State};

handle_call({delete_objects, Bucket, Keys}, _From, State) ->
    lists:foreach(fun(K) -> ets:delete(?OBJECTS_TAB, {Bucket, K}) end, Keys),
    {reply, ok, State};

handle_call({create_multipart, Bucket, Key, Opts}, _From, State) ->
    ensure_bucket(Bucket),
    UploadId = hex_encode(crypto:strong_rand_bytes(16)),
    ets:insert(?UPLOADS_TAB, {UploadId, #{
        bucket => Bucket,
        key => Key,
        opts => Opts,
        parts => #{}
    }}),
    {reply, {ok, #{<<"upload_id">> => UploadId, <<"key">> => Key, <<"bucket">> => Bucket}}, State};

handle_call({upload_part, UploadId, PartNum, Body}, _From, State) ->
    case ets:lookup(?UPLOADS_TAB, UploadId) of
        [{_, #{parts := Parts} = Upload}] ->
            Etag = md5_hex(Body),
            Updated = Upload#{parts => Parts#{PartNum => #{etag => Etag, body => Body}}},
            ets:insert(?UPLOADS_TAB, {UploadId, Updated}),
            {reply, {ok, #{<<"part_number">> => PartNum, <<"etag">> => Etag}}, State};
        [] ->
            {reply, {error, not_found}, State}
    end;

handle_call({complete_multipart, UploadId, PartSpecs}, _From, State) ->
    case ets:lookup(?UPLOADS_TAB, UploadId) of
        [{_, #{bucket := Bucket, key := Key, opts := Opts, parts := Parts}}] ->
            OrderedNums = case PartSpecs of
                [] -> lists:sort(maps:keys(Parts));
                _ -> [workerd_rpc_config:to_integer(maps:get(<<"part_number">>, P, maps:get(<<"partNumber">>, P, 1)), 1) || P <- PartSpecs]
            end,
            Combined = iolist_to_binary([
                maps:get(body, maps:get(N, Parts, #{body => <<>>})) || N <- OrderedNums
            ]),
            Obj = make_object(Key, Combined, Opts),
            ets:insert(?OBJECTS_TAB, {{Bucket, Key}, Obj}),
            ets:delete(?UPLOADS_TAB, UploadId),
            {reply, {ok, format_object_meta(Obj)}, State};
        [] ->
            {reply, {error, not_found}, State}
    end;

handle_call({abort_multipart, UploadId}, _From, State) ->
    ets:delete(?UPLOADS_TAB, UploadId),
    {reply, ok, State};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

%%%===================================================================
%%% Internal Helpers
%%%===================================================================

ensure_bucket(Bucket) ->
    case ets:lookup(?BUCKETS_TAB, Bucket) of
        [{_, _}] ->
            ok;
        [] ->
            Now = erlang:system_time(millisecond),
            ets:insert(?BUCKETS_TAB, {Bucket, #{
                <<"name">> => Bucket,
                <<"created_at_ms">> => Now
            }})
    end.

make_object(Key, Body, Opts) ->
    Now = erlang:system_time(millisecond),
    HttpMeta = workerd_rpc_config:ensure_map(
        maps:get(<<"http_metadata">>, Opts, maps:get(<<"httpMetadata">>, Opts, #{}))
    ),
    CustomMeta = workerd_rpc_config:ensure_map(
        maps:get(<<"custom_metadata">>, Opts, maps:get(<<"customMetadata">>, Opts, #{}))
    ),
    #{
        key => Key,
        body => Body,
        size => byte_size(Body),
        etag => md5_hex(Body),
        http_metadata => HttpMeta,
        custom_metadata => CustomMeta,
        uploaded_ms => Now
    }.

format_object_meta(#{
    key := Key,
    size := Size,
    etag := Etag,
    http_metadata := HttpMeta,
    custom_metadata := CustomMeta,
    uploaded_ms := UploadedMs
}) ->
    #{
        <<"key">> => Key,
        <<"size">> => Size,
        <<"etag">> => Etag,
        <<"http_etag">> => <<"\"", Etag/binary, "\"">>,
        <<"http_metadata">> => HttpMeta,
        <<"custom_metadata">> => CustomMeta,
        <<"uploaded_ms">> => UploadedMs
    }.

apply_delimiter(Items, _PrefixLen, <<>>) ->
    {Items, []};
apply_delimiter(Items, PrefixLen, Delim) ->
    {ObjsRev, PrefixesMap} = lists:foldl(
        fun({Key, Meta}, {AccO, AccP}) ->
            Rest = binary:part(Key, PrefixLen, byte_size(Key) - PrefixLen),
            case binary:match(Rest, Delim) of
                nomatch ->
                    {[{Key, Meta} | AccO], AccP};
                {Pos, Len} ->
                    SubPrefix = binary:part(Key, 0, PrefixLen + Pos + Len),
                    {AccO, AccP#{SubPrefix => true}}
            end
        end,
        {[], #{}},
        Items
    ),
    {lists:reverse(ObjsRev), maps:keys(PrefixesMap)}.

md5_hex(Bin) ->
    hex_encode(crypto:hash(md5, Bin)).

hex_encode(Bin) ->
    iolist_to_binary([io_lib:format("~2.16.0b", [B]) || <<B>> <= Bin]).
