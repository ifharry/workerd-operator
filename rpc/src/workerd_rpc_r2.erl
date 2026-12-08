-module(workerd_rpc_r2).
-behaviour(gen_server).

-export([
    start_link/0,
    configure_bucket/2,
    get_backing/1,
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
-define(BACKINGS_TAB, workerd_rpc_r2_backings).
-define(OBJECTS_TAB, workerd_rpc_r2_objects).
-define(UPLOADS_TAB, workerd_rpc_r2_uploads).

%%%===================================================================
%%% Public API
%%%===================================================================

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

configure_bucket(Bucket, ConfigMap) when is_map(ConfigMap) ->
    gen_server:call(?MODULE, {configure_bucket, workerd_rpc_config:to_binary(Bucket), ConfigMap}).

get_backing(Bucket) ->
    B = workerd_rpc_config:to_binary(Bucket),
    case resolve_backing(B) of
        {ok, Cfg} -> {ok, redact_backing(B, Cfg)};
        {error, Code, Msg} -> {error, Code, Msg}
    end.

bucket_create(Bucket) ->
    gen_server:call(?MODULE, {bucket_create, workerd_rpc_config:to_binary(Bucket)}).

bucket_delete(Bucket) ->
    gen_server:call(?MODULE, {bucket_delete, workerd_rpc_config:to_binary(Bucket)}).

bucket_list() ->
    All = [decorate_bucket_meta(Meta) || {_Name, Meta} <- ets:tab2list(?BUCKETS_TAB)],
    lists:sort(fun(A, B) -> maps:get(<<"name">>, A) =< maps:get(<<"name">>, B) end, All).

put_object(Bucket, Key, Body, Opts) when is_binary(Body), is_map(Opts) ->
    B = workerd_rpc_config:to_binary(Bucket),
    K = workerd_rpc_config:to_binary(Key),
    case resolve_backing(B) of
        {error, Code, Msg} ->
            {error, Code, Msg};
        {ok, #{<<"provider">> := <<"s3">>} = Cfg} ->
            _ = bucket_create(B),
            workerd_rpc_s3:put_object(Cfg, K, Body, Opts);
        {ok, #{<<"provider">> := <<"filesystem">>} = Cfg} ->
            _ = bucket_create(B),
            fs_put_object(Cfg, K, Body, Opts);
        {ok, #{<<"provider">> := <<"memory">>}} ->
            gen_server:call(?MODULE, {put_object, B, K, Body, Opts})
    end.

get_object(Bucket, Key) ->
    B = workerd_rpc_config:to_binary(Bucket),
    K = workerd_rpc_config:to_binary(Key),
    case resolve_backing(B) of
        {error, Code, Msg} ->
            {error, Code, Msg};
        {ok, #{<<"provider">> := <<"s3">>} = Cfg} ->
            workerd_rpc_s3:get_object(Cfg, K);
        {ok, #{<<"provider">> := <<"filesystem">>} = Cfg} ->
            fs_get_object(Cfg, K);
        {ok, #{<<"provider">> := <<"memory">>}} ->
            case ets:lookup(?OBJECTS_TAB, {B, K}) of
                [{_, Obj}] -> {ok, Obj};
                [] -> {error, not_found}
            end
    end.

head_object(Bucket, Key) ->
    B = workerd_rpc_config:to_binary(Bucket),
    K = workerd_rpc_config:to_binary(Key),
    case resolve_backing(B) of
        {error, Code, Msg} ->
            {error, Code, Msg};
        {ok, #{<<"provider">> := <<"s3">>} = Cfg} ->
            workerd_rpc_s3:head_object(Cfg, K);
        {ok, #{<<"provider">> := <<"filesystem">>} = Cfg} ->
            fs_head_object(Cfg, K);
        {ok, #{<<"provider">> := <<"memory">>}} ->
            case ets:lookup(?OBJECTS_TAB, {B, K}) of
                [{_, Obj}] -> {ok, maps:remove(body, Obj)};
                [] -> {error, not_found}
            end
    end.

delete_object(Bucket, Key) ->
    delete_objects(Bucket, [Key]).

delete_objects(Bucket, Keys) when is_list(Keys) ->
    B = workerd_rpc_config:to_binary(Bucket),
    KeyBins = [workerd_rpc_config:to_binary(K) || K <- Keys],
    case resolve_backing(B) of
        {error, Code, Msg} ->
            {error, Code, Msg};
        {ok, #{<<"provider">> := <<"s3">>} = Cfg} ->
            lists:foreach(fun(K) -> _ = workerd_rpc_s3:delete_object(Cfg, K) end, KeyBins),
            ok;
        {ok, #{<<"provider">> := <<"filesystem">>} = Cfg} ->
            lists:foreach(fun(K) -> _ = fs_delete_object(Cfg, K) end, KeyBins),
            ok;
        {ok, #{<<"provider">> := <<"memory">>}} ->
            gen_server:call(?MODULE, {delete_objects, B, KeyBins})
    end.

list_objects(Bucket, Opts) when is_map(Opts) ->
    B = workerd_rpc_config:to_binary(Bucket),
    case resolve_backing(B) of
        {error, Code, Msg} ->
            {error, Code, Msg};
        {ok, #{<<"provider">> := <<"s3">>} = Cfg} ->
            workerd_rpc_s3:list_objects(Cfg, Opts);
        {ok, #{<<"provider">> := <<"filesystem">>} = Cfg} ->
            {ok, fs_list_objects(Cfg, Opts)};
        {ok, #{<<"provider">> := <<"memory">>}} ->
            {ok, mem_list_objects(B, Opts)}
    end.

create_multipart_upload(Bucket, Key, Opts) when is_map(Opts) ->
    B = workerd_rpc_config:to_binary(Bucket),
    case resolve_backing(B) of
        {error, Code, Msg} ->
            {error, Code, Msg};
        {ok, _} ->
            gen_server:call(?MODULE, {
                create_multipart,
                B,
                workerd_rpc_config:to_binary(Key),
                Opts
            })
    end.

upload_part(UploadId, PartNumber, Body) when is_binary(Body) ->
    gen_server:call(?MODULE, {
        upload_part,
        workerd_rpc_config:to_binary(UploadId),
        workerd_rpc_config:to_integer(PartNumber, 1),
        Body
    }).

complete_multipart_upload(UploadId, PartSpecs) when is_list(PartSpecs) ->
    case gen_server:call(?MODULE, {take_multipart, workerd_rpc_config:to_binary(UploadId), PartSpecs}) of
        {ok, {Bucket, Key, Combined, Opts}} ->
            put_object(Bucket, Key, Combined, Opts);
        Err ->
            Err
    end.

abort_multipart_upload(UploadId) ->
    gen_server:call(?MODULE, {abort_multipart, workerd_rpc_config:to_binary(UploadId)}).

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init([]) ->
    ets:new(?BUCKETS_TAB, [named_table, set, protected, {read_concurrency, true}]),
    ets:new(?BACKINGS_TAB, [named_table, set, protected, {read_concurrency, true}]),
    ets:new(?OBJECTS_TAB, [named_table, ordered_set, protected, {read_concurrency, true}]),
    ets:new(?UPLOADS_TAB, [named_table, set, protected, {read_concurrency, true}]),
    {ok, #{}}.

handle_call({configure_bucket, Bucket, ConfigMap}, _From, State) ->
    Provider = string:lowercase(workerd_rpc_config:to_binary(maps:get(<<"provider">>, ConfigMap, <<"memory">>))),
    Norm = case Provider of
        <<"s3">> ->
            #{
                <<"provider">> => <<"s3">>,
                <<"endpoint">> => string:trim(workerd_rpc_config:to_binary(maps:get(<<"endpoint">>, ConfigMap, <<>>)), trailing, "/"),
                <<"region">> => workerd_rpc_config:to_binary(maps:get(<<"region">>, ConfigMap, <<"us-east-1">>)),
                <<"backing_bucket">> => workerd_rpc_config:to_binary(maps:get(<<"backing_bucket">>, ConfigMap, Bucket)),
                <<"prefix">> => workerd_rpc_config:to_binary(maps:get(<<"prefix">>, ConfigMap, <<>>)),
                <<"access_key_id">> => workerd_rpc_config:to_binary(maps:get(<<"access_key_id">>, ConfigMap, <<>>)),
                <<"secret_access_key">> => workerd_rpc_config:to_binary(maps:get(<<"secret_access_key">>, ConfigMap, <<>>))
            };
        <<"filesystem">> ->
            DefaultPath = filename:join(binary_to_list(workerd_rpc_config:r2_data_dir()), binary_to_list(Bucket)),
            Path = workerd_rpc_config:to_binary(maps:get(<<"path">>, ConfigMap, list_to_binary(DefaultPath))),
            _ = filelib:ensure_dir(binary_to_list(Path) ++ "/.keep"),
            #{
                <<"provider">> => <<"filesystem">>,
                <<"path">> => Path
            };
        _ ->
            #{<<"provider">> => <<"memory">>}
    end,
    ensure_bucket(Bucket),
    ets:insert(?BACKINGS_TAB, {Bucket, Norm}),
    {reply, {ok, #{
        <<"configured">> => true,
        <<"bucket">> => Bucket,
        <<"provider">> => maps:get(<<"provider">>, Norm),
        <<"backing">> => redact_backing(Bucket, Norm)
    }}, State};

handle_call({bucket_create, Bucket}, _From, State) ->
    ensure_bucket(Bucket),
    [{_, Meta}] = ets:lookup(?BUCKETS_TAB, Bucket),
    {reply, {ok, decorate_bucket_meta(Meta)}, State};

handle_call({bucket_delete, Bucket}, _From, State) ->
    ets:delete(?BUCKETS_TAB, Bucket),
    ets:delete(?BACKINGS_TAB, Bucket),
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

handle_call({take_multipart, UploadId, PartSpecs}, _From, State) ->
    case ets:lookup(?UPLOADS_TAB, UploadId) of
        [{_, #{bucket := Bucket, key := Key, opts := Opts, parts := Parts}}] ->
            OrderedNums = case PartSpecs of
                [] -> lists:sort(maps:keys(Parts));
                _ -> [workerd_rpc_config:to_integer(maps:get(<<"part_number">>, P, maps:get(<<"partNumber">>, P, 1)), 1) || P <- PartSpecs]
            end,
            Combined = iolist_to_binary([
                maps:get(body, maps:get(N, Parts, #{body => <<>>})) || N <- OrderedNums
            ]),
            ets:delete(?UPLOADS_TAB, UploadId),
            {reply, {ok, {Bucket, Key, Combined, Opts}}, State};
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
%%% Backing Resolution & Enforcement (PROTOCOL.md §7.3)
%%%===================================================================

resolve_backing(Bucket) ->
    case ets:lookup(?BACKINGS_TAB, Bucket) of
        [{_, Cfg}] ->
            {ok, Cfg};
        [] ->
            case workerd_rpc_config:r2_backend() of
                <<"s3">> ->
                    case workerd_rpc_config:r2_default_s3() of
                        undefined ->
                            maybe_require_backing(Bucket);
                        DefaultS3 ->
                            %% Isolate logical bucket under prefix <bucket>/ if no explicit prefix
                            BasePrefix = maps:get(<<"prefix">>, DefaultS3, <<>>),
                            {ok, DefaultS3#{<<"prefix">> => <<BasePrefix/binary, Bucket/binary, "/">>}}
                    end;
                <<"filesystem">> ->
                    Path = list_to_binary(filename:join(binary_to_list(workerd_rpc_config:r2_data_dir()), binary_to_list(Bucket))),
                    {ok, #{<<"provider">> => <<"filesystem">>, <<"path">> => Path}};
                _ ->
                    maybe_require_backing(Bucket)
            end
    end.

maybe_require_backing(Bucket) ->
    case workerd_rpc_config:r2_require_backing_bucket() of
        true ->
            Msg = <<"R2 bucket '", Bucket/binary,
                    "' has no backing bucket configured; attach an S3/MinIO/filesystem backing bucket via WorkerdCluster CRD, Helm, or the Web UI">>,
            {error, <<"r2_backing_required">>, Msg};
        false ->
            {ok, #{<<"provider">> => <<"memory">>}}
    end.

redact_backing(Bucket, #{<<"provider">> := <<"s3">>} = Cfg) ->
    BackingBucket = maps:get(<<"backing_bucket">>, Cfg, <<>>),
    Prefix = maps:get(<<"prefix">>, Cfg, <<>>),
    Summary = <<"s3://", BackingBucket/binary, "/", Prefix/binary>>,
    #{
        <<"bucket">> => Bucket,
        <<"configured">> => true,
        <<"provider">> => <<"s3">>,
        <<"endpoint">> => maps:get(<<"endpoint">>, Cfg, <<>>),
        <<"region">> => maps:get(<<"region">>, Cfg, <<"us-east-1">>),
        <<"backing_bucket">> => BackingBucket,
        <<"prefix">> => Prefix,
        <<"has_credentials">> => maps:get(<<"access_key_id">>, Cfg, <<>>) =/= <<>>,
        <<"summary">> => Summary
    };
redact_backing(Bucket, #{<<"provider">> := <<"filesystem">>} = Cfg) ->
    Path = maps:get(<<"path">>, Cfg, <<>>),
    #{
        <<"bucket">> => Bucket,
        <<"configured">> => true,
        <<"provider">> => <<"filesystem">>,
        <<"path">> => Path,
        <<"summary">> => <<"fs://", Path/binary>>
    };
redact_backing(Bucket, _Cfg) ->
    #{
        <<"bucket">> => Bucket,
        <<"configured">> => true,
        <<"provider">> => <<"memory">>,
        <<"summary">> => <<"memory://", Bucket/binary>>
    }.

decorate_bucket_meta(#{<<"name">> := Name} = Meta) ->
    BackingInfo = case resolve_backing(Name) of
        {ok, Cfg} -> redact_backing(Name, Cfg);
        {error, _, Msg} -> #{<<"configured">> => false, <<"provider">> => <<"unconfigured">>, <<"error">> => Msg}
    end,
    Meta#{<<"backing">> => BackingInfo}.

%%%===================================================================
%%% Filesystem (PVC) Backend
%%%===================================================================

fs_put_object(#{<<"path">> := BaseDir}, Key, Body, Opts) ->
    case safe_fs_paths(BaseDir, Key) of
        {error, Msg} ->
            {error, <<"invalid_key">>, Msg};
        {ok, DataPath, MetaPath} ->
            ok = filelib:ensure_dir(DataPath),
            ok = filelib:ensure_dir(MetaPath),
            Obj = make_object(Key, Body, Opts),
            MetaJson = workerd_rpc_config:json_encode(format_object_meta(Obj)),
            ok = file:write_file(DataPath, Body),
            ok = file:write_file(MetaPath, MetaJson),
            {ok, format_object_meta(Obj)}
    end.

fs_get_object(#{<<"path">> := BaseDir}, Key) ->
    case safe_fs_paths(BaseDir, Key) of
        {error, _} ->
            {error, not_found};
        {ok, DataPath, MetaPath} ->
            case file:read_file(DataPath) of
                {ok, Body} ->
                    Meta = read_fs_meta(MetaPath, Key, Body),
                    {ok, Meta#{body => Body}};
                {error, enoent} ->
                    {error, not_found};
                {error, Reason} ->
                    {error, <<"fs_io_error">>, workerd_rpc_config:to_binary(Reason)}
            end
    end.

fs_head_object(Cfg, Key) ->
    case fs_get_object(Cfg, Key) of
        {ok, Obj} -> {ok, maps:remove(body, Obj)};
        Err -> Err
    end.

fs_delete_object(#{<<"path">> := BaseDir}, Key) ->
    case safe_fs_paths(BaseDir, Key) of
        {ok, DataPath, MetaPath} ->
            _ = file:delete(DataPath),
            _ = file:delete(MetaPath),
            ok;
        _ ->
            ok
    end.

fs_list_objects(#{<<"path">> := BaseDir}, Opts) ->
    Prefix = workerd_rpc_config:to_binary(maps:get(<<"prefix">>, Opts, <<>>)),
    Delimiter = workerd_rpc_config:to_binary(maps:get(<<"delimiter">>, Opts, <<>>)),
    Cursor = workerd_rpc_config:to_binary(maps:get(<<"cursor">>, Opts, <<>>)),
    Limit = max(1, workerd_rpc_config:to_integer(maps:get(<<"limit">>, Opts, 1000), 1000)),
    PrefixLen = byte_size(Prefix),
    Root = binary_to_list(BaseDir),
    AllFiles = collect_fs_keys(Root, ""),
    Items = lists:filtermap(
        fun(RelKeyStr) ->
            Key = list_to_binary(RelKeyStr),
            Match = (PrefixLen =:= 0 orelse (byte_size(Key) >= PrefixLen andalso binary:part(Key, 0, PrefixLen) =:= Prefix))
                    andalso (Cursor =:= <<>> orelse Key > Cursor),
            case Match of
                false ->
                    false;
                true ->
                    {ok, DataPath, MetaPath} = safe_fs_paths(BaseDir, Key),
                    case file:read_file(DataPath) of
                        {ok, Body} ->
                            Obj = read_fs_meta(MetaPath, Key, Body),
                            {true, {Key, format_object_meta(Obj)}};
                        _ ->
                            false
                    end
            end
        end,
        AllFiles
    ),
    Sorted = lists:sort(fun({K1, _}, {K2, _}) -> K1 =< K2 end, Items),
    paginate_r2_items(Sorted, PrefixLen, Delimiter, Limit).

collect_fs_keys(Root, RelDir) ->
    Dir = case RelDir of "" -> Root; _ -> filename:join(Root, RelDir) end,
    case file:list_dir(Dir) of
        {ok, Entries} ->
            lists:flatmap(
                fun
                    (".meta") -> [];
                    (".keep") -> [];
                    (Entry) ->
                        Rel = case RelDir of "" -> Entry; _ -> RelDir ++ "/" ++ Entry end,
                        Full = filename:join(Root, Rel),
                        case filelib:is_dir(Full) of
                            true -> collect_fs_keys(Root, Rel);
                            false -> [Rel]
                        end
                end,
                Entries
            );
        _ ->
            []
    end.

safe_fs_paths(BaseDir, Key) ->
    Segments = binary:split(Key, <<"/">>, [global]),
    case lists:any(fun(S) -> S =:= <<"..">> orelse S =:= <<".meta">> end, Segments) of
        true ->
            {error, <<"Path traversal not allowed in R2 key">>};
        false ->
            Root = binary_to_list(BaseDir),
            KeyStr = binary_to_list(Key),
            DataPath = filename:join(Root, KeyStr),
            MetaPath = filename:join([Root, ".meta", KeyStr ++ ".json"]),
            {ok, DataPath, MetaPath}
    end.

read_fs_meta(MetaPath, Key, Body) ->
    case file:read_file(MetaPath) of
        {ok, Raw} ->
            case workerd_rpc_config:json_decode(Raw) of
                {ok, M} when is_map(M) ->
                    #{
                        key => Key,
                        size => maps:get(<<"size">>, M, byte_size(Body)),
                        etag => maps:get(<<"etag">>, M, md5_hex(Body)),
                        http_metadata => maps:get(<<"http_metadata">>, M, #{}),
                        custom_metadata => maps:get(<<"custom_metadata">>, M, #{}),
                        uploaded_ms => maps:get(<<"uploaded_ms">>, M, 0)
                    };
                _ ->
                    make_object(Key, Body, #{})
            end;
        _ ->
            make_object(Key, Body, #{})
    end.

%%%===================================================================
%%% Memory Listing & Common Helpers
%%%===================================================================

mem_list_objects(B, Opts) ->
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
    paginate_r2_items(Filtered, PrefixLen, Delimiter, Limit).

paginate_r2_items(Filtered, PrefixLen, Delimiter, Limit) ->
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
