-module(workerd_rpc_s3).

-export([
    sign_headers/8,
    put_object/4,
    get_object/2,
    head_object/2,
    delete_object/2,
    list_objects/2,
    parse_list_xml/2
]).

%%%===================================================================
%%% Pure-Erlang AWS SigV4 S3-Compatible Client (S3 / MinIO / GCS / R2)
%%%===================================================================

put_object(Cfg, Key, Body, Opts) ->
    Url = object_url(Cfg, Key),
    HttpMeta = workerd_rpc_config:ensure_map(
        maps:get(<<"http_metadata">>, Opts, maps:get(<<"httpMetadata">>, Opts, #{}))
    ),
    CustomMeta = workerd_rpc_config:ensure_map(
        maps:get(<<"custom_metadata">>, Opts, maps:get(<<"customMetadata">>, Opts, #{}))
    ),
    CT = workerd_rpc_config:to_binary(maps:get(<<"contentType">>, HttpMeta, <<"application/octet-stream">>)),
    ExtraHdrs = [
        {<<"content-type">>, CT}
        | [{<<"x-amz-meta-", (string:lowercase(workerd_rpc_config:to_binary(K)))/binary>>, workerd_rpc_config:to_binary(V)}
           || {K, V} <- maps:to_list(CustomMeta)]
    ],
    Headers = build_signed_headers(<<"PUT">>, Url, ExtraHdrs, Body, Cfg),
    case httpc:request(put, {binary_to_list(Url), Headers, binary_to_list(CT), Body}, [{timeout, 10000}], [{body_format, binary}]) of
        {ok, {{_, Status, _}, RespHdrs, _}} when Status >= 200, Status < 300 ->
            Etag = strip_quotes(header_val(RespHdrs, "etag", md5_hex(Body))),
            {ok, #{
                <<"key">> => Key,
                <<"size">> => byte_size(Body),
                <<"etag">> => Etag,
                <<"http_etag">> => <<"\"", Etag/binary, "\"">>,
                <<"http_metadata">> => HttpMeta,
                <<"custom_metadata">> => CustomMeta,
                <<"uploaded_ms">> => erlang:system_time(millisecond)
            }};
        {ok, {{_, Status, _}, _, RespBody}} ->
            {error, <<"s3_error">>, iolist_to_binary(io_lib:format("S3 PUT failed (~p): ~s", [Status, RespBody]))};
        {error, Reason} ->
            {error, <<"s3_io_error">>, workerd_rpc_config:to_binary(Reason)}
    end.

get_object(Cfg, Key) ->
    Url = object_url(Cfg, Key),
    Headers = build_signed_headers(<<"GET">>, Url, [], <<>>, Cfg),
    case httpc:request(get, {binary_to_list(Url), Headers}, [{timeout, 10000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, RespHdrs, RespBody}} ->
            {ok, headers_to_obj(Key, RespHdrs, RespBody)};
        {ok, {{_, 404, _}, _, _}} ->
            {error, not_found};
        {ok, {{_, Status, _}, _, RespBody}} ->
            {error, <<"s3_error">>, iolist_to_binary(io_lib:format("S3 GET failed (~p): ~s", [Status, RespBody]))};
        {error, Reason} ->
            {error, <<"s3_io_error">>, workerd_rpc_config:to_binary(Reason)}
    end.

head_object(Cfg, Key) ->
    Url = object_url(Cfg, Key),
    Headers = build_signed_headers(<<"HEAD">>, Url, [], <<>>, Cfg),
    case httpc:request(head, {binary_to_list(Url), Headers}, [{timeout, 10000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, RespHdrs, _}} ->
            Obj = headers_to_obj(Key, RespHdrs, <<>>),
            Size = workerd_rpc_config:to_integer(header_val(RespHdrs, "content-length", <<"0">>), 0),
            {ok, maps:remove(body, Obj#{size => Size})};
        {ok, {{_, 404, _}, _, _}} ->
            {error, not_found};
        {ok, {{_, Status, _}, _, _}} ->
            {error, <<"s3_error">>, iolist_to_binary(io_lib:format("S3 HEAD failed (~p)", [Status]))};
        {error, Reason} ->
            {error, <<"s3_io_error">>, workerd_rpc_config:to_binary(Reason)}
    end.

delete_object(Cfg, Key) ->
    Url = object_url(Cfg, Key),
    Headers = build_signed_headers(<<"DELETE">>, Url, [], <<>>, Cfg),
    case httpc:request(delete, {binary_to_list(Url), Headers}, [{timeout, 10000}], [{body_format, binary}]) of
        {ok, {{_, Status, _}, _, _}} when Status >= 200, Status < 300; Status =:= 404 ->
            ok;
        {ok, {{_, Status, _}, _, RespBody}} ->
            {error, <<"s3_error">>, iolist_to_binary(io_lib:format("S3 DELETE failed (~p): ~s", [Status, RespBody]))};
        {error, Reason} ->
            {error, <<"s3_io_error">>, workerd_rpc_config:to_binary(Reason)}
    end.

list_objects(Cfg, Opts) ->
    BasePrefix = workerd_rpc_config:to_binary(maps:get(<<"prefix">>, Cfg, <<>>)),
    ReqPrefix = workerd_rpc_config:to_binary(maps:get(<<"prefix">>, Opts, <<>>)),
    FullPrefix = <<BasePrefix/binary, ReqPrefix/binary>>,
    Delimiter = workerd_rpc_config:to_binary(maps:get(<<"delimiter">>, Opts, <<>>)),
    Cursor = workerd_rpc_config:to_binary(maps:get(<<"cursor">>, Opts, <<>>)),
    Limit = max(1, workerd_rpc_config:to_integer(maps:get(<<"limit">>, Opts, 1000), 1000)),
    Params0 = [
        {<<"list-type">>, <<"2">>},
        {<<"max-keys">>, integer_to_binary(Limit)}
    ],
    Params1 = case FullPrefix of <<>> -> Params0; _ -> [{<<"prefix">>, FullPrefix} | Params0] end,
    Params2 = case Delimiter of <<>> -> Params1; _ -> [{<<"delimiter">>, Delimiter} | Params1] end,
    Params3 = case Cursor of <<>> -> Params2; _ -> [{<<"continuation-token">>, Cursor} | Params2] end,
    SortedParams = lists:sort(fun({K1, _}, {K2, _}) -> K1 =< K2 end, Params3),
    QueryStr = iolist_to_binary(lists:join(<<"&">>, [
        <<(uri_encode_aws(K))/binary, "=", (uri_encode_aws(V))/binary>> || {K, V} <- SortedParams
    ])),
    BucketUrl = bucket_url(Cfg),
    Url = <<BucketUrl/binary, "?", QueryStr/binary>>,
    Headers = build_signed_headers(<<"GET">>, Url, [], <<>>, Cfg),
    case httpc:request(get, {binary_to_list(Url), Headers}, [{timeout, 10000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, RespBody}} ->
            {ok, parse_list_xml(RespBody, BasePrefix)};
        {ok, {{_, Status, _}, _, RespBody}} ->
            {error, <<"s3_error">>, iolist_to_binary(io_lib:format("S3 LIST failed (~p): ~s", [Status, RespBody]))};
        {error, Reason} ->
            {error, <<"s3_io_error">>, workerd_rpc_config:to_binary(Reason)}
    end.

%%%===================================================================
%%% AWS Signature Version 4 (HMAC-SHA256)
%%%===================================================================

build_signed_headers(Method, Url, ExtraHeaders, Payload, Cfg) ->
    Region = workerd_rpc_config:to_binary(maps:get(<<"region">>, Cfg, <<"us-east-1">>)),
    AccessKey = workerd_rpc_config:to_binary(maps:get(<<"access_key_id">>, Cfg, <<>>)),
    SecretKey = workerd_rpc_config:to_binary(maps:get(<<"secret_access_key">>, Cfg, <<>>)),
    case AccessKey =/= <<>> andalso SecretKey =/= <<>> of
        true ->
            Signed = sign_headers(Method, Url, ExtraHeaders, Payload, Region, AccessKey, SecretKey, calendar:universal_time()),
            [{binary_to_list(K), binary_to_list(V)} || {K, V} <- Signed, string:lowercase(K) =/= <<"host">>];
        false ->
            [{binary_to_list(K), binary_to_list(V)} || {K, V} <- ExtraHeaders]
    end.

sign_headers(Method, Url, ExtraHeaders, Payload, Region, AccessKey, SecretKey, {{Y, Mo, D}, {H, Mi, S}}) ->
    DateStamp = iolist_to_binary(io_lib:format("~4..0B~2..0B~2..0B", [Y, Mo, D])),
    AmzDate = iolist_to_binary(io_lib:format("~sT~2..0B~2..0B~2..0BZ", [DateStamp, H, Mi, S])),
    Parsed = uri_string:parse(binary_to_list(Url)),
    Host0 = list_to_binary(maps:get(host, Parsed, "localhost")),
    Host = case maps:get(port, Parsed, undefined) of
        undefined -> Host0;
        80 -> Host0;
        443 -> Host0;
        P -> <<Host0/binary, ":", (integer_to_binary(P))/binary>>
    end,
    RawPath = case maps:get(path, Parsed, "") of
        "" -> <<"/">>;
        PathStr -> list_to_binary(PathStr)
    end,
    CanonQuery = canonical_query(list_to_binary(maps:get(query, Parsed, ""))),
    PayloadHash = sha256_hex(Payload),
    BaseHdrs = [
        {<<"host">>, Host},
        {<<"x-amz-content-sha256">>, PayloadHash},
        {<<"x-amz-date">>, AmzDate}
    ],
    AllHdrsMap = lists:foldl(
        fun({K, V}, Acc) -> Acc#{string:lowercase(workerd_rpc_config:to_binary(K)) => string:trim(workerd_rpc_config:to_binary(V))} end,
        #{},
        ExtraHeaders ++ BaseHdrs
    ),
    SortedHdrs = lists:sort(fun({K1, _}, {K2, _}) -> K1 =< K2 end, maps:to_list(AllHdrsMap)),
    CanonHeaders = iolist_to_binary([[K, <<":">>, V, <<"\n">>] || {K, V} <- SortedHdrs]),
    SignedHeaders = iolist_to_binary(lists:join(<<";">>, [K || {K, _} <- SortedHdrs])),
    CanonReq = iolist_to_binary([
        Method, <<"\n">>,
        RawPath, <<"\n">>,
        CanonQuery, <<"\n">>,
        CanonHeaders, <<"\n">>,
        SignedHeaders, <<"\n">>,
        PayloadHash
    ]),
    Scope = <<DateStamp/binary, "/", Region/binary, "/s3/aws4_request">>,
    StringToSign = iolist_to_binary([
        <<"AWS4-HMAC-SHA256\n">>,
        AmzDate, <<"\n">>,
        Scope, <<"\n">>,
        sha256_hex(CanonReq)
    ]),
    KDate = hmac_sha256(<<"AWS4", SecretKey/binary>>, DateStamp),
    KRegion = hmac_sha256(KDate, Region),
    KService = hmac_sha256(KRegion, <<"s3">>),
    KSigning = hmac_sha256(KService, <<"aws4_request">>),
    Signature = hex_encode(hmac_sha256(KSigning, StringToSign)),
    AuthHeader = iolist_to_binary([
        <<"AWS4-HMAC-SHA256 Credential=">>, AccessKey, <<"/">>, Scope,
        <<", SignedHeaders=">>, SignedHeaders,
        <<", Signature=">>, Signature
    ]),
    SortedHdrs ++ [{<<"authorization">>, AuthHeader}].

%%%===================================================================
%%% XML ListObjectsV2 Parser & URL Helpers
%%%===================================================================

parse_list_xml(XmlBin, BasePrefix) ->
    ContentsBlocks = extract_tag_blocks(XmlBin, <<"Contents">>),
    Objects = lists:map(
        fun(Block) ->
            RawKey = extract_tag_text(Block, <<"Key">>, <<>>),
            Key = strip_prefix(RawKey, BasePrefix),
            Size = workerd_rpc_config:to_integer(extract_tag_text(Block, <<"Size">>, <<"0">>), 0),
            Etag = strip_quotes(extract_tag_text(Block, <<"ETag">>, <<>>)),
            #{
                <<"key">> => Key,
                <<"size">> => Size,
                <<"etag">> => Etag,
                <<"http_etag">> => <<"\"", Etag/binary, "\"">>,
                <<"http_metadata">> => #{},
                <<"custom_metadata">> => #{},
                <<"uploaded_ms">> => 0
            }
        end,
        ContentsBlocks
    ),
    PrefixBlocks = extract_tag_blocks(XmlBin, <<"CommonPrefixes">>),
    DelimPrefixes = [strip_prefix(extract_tag_text(B, <<"Prefix">>, <<>>), BasePrefix) || B <- PrefixBlocks],
    Truncated = string:lowercase(extract_tag_text(XmlBin, <<"IsTruncated">>, <<"false">>)) =:= <<"true">>,
    NextToken = extract_tag_text(XmlBin, <<"NextContinuationToken">>, <<>>),
    Base = #{
        <<"objects">> => Objects,
        <<"delimited_prefixes">> => lists:sort(DelimPrefixes),
        <<"truncated">> => Truncated
    },
    case Truncated andalso NextToken =/= <<>> of
        true -> Base#{<<"cursor">> => NextToken};
        false -> Base
    end.

extract_tag_blocks(Bin, Tag) ->
    Open = <<"<", Tag/binary, ">">>,
    Close = <<"</", Tag/binary, ">">>,
    extract_blocks_loop(Bin, Open, Close, []).

extract_blocks_loop(Bin, Open, Close, Acc) ->
    case binary:split(Bin, Open) of
        [_, Rest] ->
            case binary:split(Rest, Close) of
                [Inner, After] ->
                    extract_blocks_loop(After, Open, Close, [Inner | Acc]);
                _ ->
                    lists:reverse(Acc)
            end;
        _ ->
            lists:reverse(Acc)
    end.

extract_tag_text(Bin, Tag, Default) ->
    Open = <<"<", Tag/binary, ">">>,
    Close = <<"</", Tag/binary, ">">>,
    case binary:split(Bin, Open) of
        [_, Rest] ->
            case binary:split(Rest, Close) of
                [Inner, _] -> unescape_xml(Inner);
                _ -> Default
            end;
        _ ->
            Default
    end.

unescape_xml(B) ->
    B1 = binary:replace(B, <<"&quot;">>, <<"\"">>, [global]),
    B2 = binary:replace(B1, <<"&amp;">>, <<"&">>, [global]),
    B3 = binary:replace(B2, <<"&lt;">>, <<"<">>, [global]),
    binary:replace(B3, <<"&gt;">>, <<">">>, [global]).

bucket_url(Cfg) ->
    Endpoint = string:trim(workerd_rpc_config:to_binary(maps:get(<<"endpoint">>, Cfg, <<>>)), trailing, "/"),
    BackingBucket = workerd_rpc_config:to_binary(maps:get(<<"backing_bucket">>, Cfg, <<>>)),
    <<Endpoint/binary, "/", BackingBucket/binary>>.

object_url(Cfg, Key) ->
    Base = bucket_url(Cfg),
    Prefix = workerd_rpc_config:to_binary(maps:get(<<"prefix">>, Cfg, <<>>)),
    FullKey = <<Prefix/binary, Key/binary>>,
    EncodedPath = iolist_to_binary(lists:join(<<"/">>, [
        uri_encode_aws(Seg) || Seg <- binary:split(FullKey, <<"/">>, [global]), Seg =/= <<>>
    ])),
    <<Base/binary, "/", EncodedPath/binary>>.

headers_to_obj(Key, RespHdrs, Body) ->
    Etag = strip_quotes(header_val(RespHdrs, "etag", md5_hex(Body))),
    CT = header_val(RespHdrs, "content-type", <<"application/octet-stream">>),
    CustomMeta = lists:foldl(
        fun({K, V}, Acc) ->
            KL = string:lowercase(K),
            case lists:prefix("x-amz-meta-", KL) of
                true -> Acc#{list_to_binary(lists:nthtail(11, KL)) => list_to_binary(V)};
                false -> Acc
            end
        end,
        #{},
        RespHdrs
    ),
    #{
        key => Key,
        body => Body,
        size => byte_size(Body),
        etag => Etag,
        http_metadata => #{<<"contentType">> => CT},
        custom_metadata => CustomMeta,
        uploaded_ms => erlang:system_time(millisecond)
    }.

header_val([], _Name, Default) ->
    Default;
header_val([{K, V} | Rest], Name, Default) ->
    case string:lowercase(K) =:= Name of
        true -> list_to_binary(V);
        false -> header_val(Rest, Name, Default)
    end.

strip_quotes(Bin) ->
    string:trim(Bin, both, "\"").

strip_prefix(Bin, <<>>) ->
    Bin;
strip_prefix(Bin, Prefix) ->
    PLen = byte_size(Prefix),
    case byte_size(Bin) >= PLen andalso binary:part(Bin, 0, PLen) =:= Prefix of
        true -> binary:part(Bin, PLen, byte_size(Bin) - PLen);
        false -> Bin
    end.

canonical_query(<<>>) ->
    <<>>;
canonical_query(QueryBin) ->
    Pairs = [
        case binary:split(Pair, <<"=">>) of
            [K, V] -> {K, V};
            [K] -> {K, <<>>}
        end
        || Pair <- binary:split(QueryBin, <<"&">>, [global]), Pair =/= <<>>
    ],
    Sorted = lists:sort(Pairs),
    iolist_to_binary(lists:join(<<"&">>, [<<K/binary, "=", V/binary>> || {K, V} <- Sorted])).

uri_encode_aws(Bin) ->
    iolist_to_binary([
        case is_unreserved(C) of
            true -> <<C>>;
            false -> io_lib:format("%~2.16.0B", [C])
        end
        || <<C>> <= Bin
    ]).

is_unreserved(C) ->
    (C >= $A andalso C =< $Z) orelse (C >= $a andalso C =< $z) orelse
    (C >= $0 andalso C =< $9) orelse C =:= $- orelse C =:= $_ orelse C =:= $. orelse C =:= $~.

hmac_sha256(Key, Data) ->
    crypto:mac(hmac, sha256, Key, Data).

sha256_hex(Data) ->
    hex_encode(crypto:hash(sha256, Data)).

md5_hex(Data) ->
    hex_encode(crypto:hash(md5, Data)).

hex_encode(Bin) ->
    iolist_to_binary([io_lib:format("~2.16.0b", [B]) || <<B>> <= Bin]).
