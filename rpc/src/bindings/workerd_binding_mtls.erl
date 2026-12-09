-module(workerd_binding_mtls).
-behaviour(workerd_native_binding).

%% Cloudflare Workers mTLS Certificates binding ([[mtls_certificates]], type: mtls_certificate).
%% JS API: env.MTLS_CERT.fetch(input, init?)
%%
%% Real mutual-TLS downstream connector using Erlang/OTP ssl + httpc + public_key.
%% Certificate configuration sources (checked live):
%%   1. Runtime ETS table (managed via upsert_cert / delete_cert)
%%   2. BINDING_MTLS_CERTS_JSON env var:
%%        - JSON object: { "<cert_id>": { "cert_pem": "...", "key_pem": "...", "ca_pem": "..." } }
%%        - or JSON array (Helm values.bindings.mtls.certificates[]):
%%          [ { "id": "<cert_id>", "cert_pem": "...", "key_pem": "...", "ca_pem": "..." } ]
%%   3. BINDING_MTLS_CERT_PATH + BINDING_MTLS_KEY_PATH (+ optional BINDING_MTLS_CA_PATH, BINDING_MTLS_CERT_ID)
%%   4. BINDINGS_CONFIG_JSON -> mtls.certificates / mtls.{cert_path,key_path,cert_pem,key_pem}
%%
%% Returns {error, <<"downstream_not_configured">>, Msg} (HTTP 412) whenever required
%% client certificate / private key material is missing.

-export([
    info/0,
    init/1,
    handle_rpc/3,
    stats/0
]).

-define(CERTS_TAB, workerd_binding_mtls_certs).
-define(DEFAULT_TIMEOUT_MS, 15000).
-define(MAX_TIMEOUT_MS, 60000).
-define(DOWNSTREAM_HINT,
    <<"Configure client TLS certificate and private key via BINDING_MTLS_CERTS_JSON "
      "(map of certificate_id -> {cert_pem, key_pem, ca_pem}) or "
      "BINDING_MTLS_CERT_PATH and BINDING_MTLS_KEY_PATH "
      "(Helm: bindings.mtls.enabled=true and bindings.mtls.certificates[]).">>).

%%%===================================================================
%%% workerd_native_binding callbacks
%%%===================================================================

info() ->
    #{
        key => <<"mtls">>,
        name => <<"mTLS">>,
        wrangler_types => [<<"mtls_certificate">>],
        category => <<"Security & Networking">>,
        description => <<"Outbound mutual-TLS fetch presenting client X.509 certificates">>,
        toml_block => <<"[[mtls_certificates]]">>,
        docs_url => <<"https://developers.cloudflare.com/workers/runtime-apis/bindings/mtls/">>,
        default_enabled => true,
        backend => <<"ssl_httpc">>,
        requires_downstream => true,
        downstream_configured => is_configured(),
        downstream_provider => <<"k8s_tls_secrets">>,
        downstream_hint => ?DOWNSTREAM_HINT,
        methods => [<<"fetch">>, <<"upsert_cert">>, <<"list_certs">>, <<"get_cert">>, <<"delete_cert">>]
    }.

init(_Config) ->
    ensure_table(),
    _ = application:ensure_all_started(crypto),
    _ = application:ensure_all_started(public_key),
    _ = application:ensure_all_started(ssl),
    _ = application:ensure_all_started(inets),
    ok.

stats() ->
    Certs = load_all_certs(),
    Count = maps:size(Certs),
    #{
        <<"resource_count">> => Count,
        <<"requires_downstream">> => true,
        <<"downstream_configured">> => Count > 0,
        <<"downstream_provider">> => <<"k8s_tls_secrets">>,
        <<"downstream_hint">> => ?DOWNSTREAM_HINT
    }.

handle_rpc(<<"fetch">>, Payload, Meta) ->
    handle_fetch(Payload, Meta);
handle_rpc(<<"upsert_cert">>, Payload, _Meta) ->
    handle_upsert_cert(Payload);
handle_rpc(<<"list_certs">>, _Payload, _Meta) ->
    handle_list_certs();
handle_rpc(<<"get_cert">>, Payload, _Meta) ->
    handle_get_cert(Payload);
handle_rpc(<<"delete_cert">>, Payload, _Meta) ->
    handle_delete_cert(Payload);
handle_rpc(Op, _Payload, _Meta) ->
    {error, <<"unsupported_op">>, <<"mTLS binding does not support op '", Op/binary, "'">>}.

%%%===================================================================
%%% mTLS Outbound Fetch
%%%===================================================================

handle_fetch(Payload, _Meta) ->
    ensure_table(),
    Certs = load_all_certs(),
    case maps:size(Certs) of
        0 ->
            {error, <<"downstream_not_configured">>, ?DOWNSTREAM_HINT};
        _ ->
            RequestedId = extract_cert_id(Payload),
            case resolve_cert(RequestedId, Certs) of
                {error, not_configured, Msg} ->
                    {error, <<"downstream_not_configured">>, Msg};
                {ok, ResolvedId, CertEntry} ->
                    do_mtls_fetch(ResolvedId, CertEntry, Payload)
            end
    end.

do_mtls_fetch(CertId, CertEntry, Payload) ->
    UrlBin = trim_bin(maps:get(<<"url">>, Payload, <<>>)),
    case validate_https_url(UrlBin) of
        {error, Code, Msg} ->
            {error, Code, Msg};
        ok ->
            case build_ssl_opts(CertEntry, Payload) of
                {error, Code, Msg} ->
                    {error, Code, Msg};
                {ok, SslOpts} ->
                    execute_httpc_mtls(CertId, UrlBin, SslOpts, Payload)
            end
    end.

execute_httpc_mtls(CertId, UrlBin, SslOpts, Payload) ->
    _ = application:ensure_all_started(ssl),
    _ = application:ensure_all_started(inets),
    case parse_method(maps:get(<<"method">>, Payload, <<"GET">>)) of
        {error, Code, Msg} ->
            {error, Code, Msg};
        {ok, MethodAtom} ->
            case decode_request_body(Payload) of
                {error, Code, Msg} ->
                    {error, Code, Msg};
                {ok, BodyBin} ->
                    RawHeaders = parse_request_headers(maps:get(<<"headers">>, Payload, #{})),
                    {ContentType, FilteredHeaders} = split_content_type(RawHeaders),
                    TimeoutMs = clamp_timeout(
                        workerd_rpc_config:to_integer(
                            maps:get(<<"timeout_ms">>, Payload, maps:get(<<"timeoutMs">>, Payload, ?DEFAULT_TIMEOUT_MS)),
                            ?DEFAULT_TIMEOUT_MS
                        )
                    ),
                    AutoRedirect = case string:lowercase(trim_bin(maps:get(<<"redirect">>, Payload, <<"follow">>))) of
                        <<"manual">> -> false;
                        <<"error">> -> false;
                        _ -> true
                    end,
                    UrlStr = binary_to_list(UrlBin),
                    HttpOpts = [
                        {timeout, TimeoutMs},
                        {connect_timeout, min(TimeoutMs, 10000)},
                        {autoredirect, AutoRedirect},
                        {ssl, SslOpts}
                    ],
                    Opts = [{body_format, binary}],
                    Request = build_httpc_request(MethodAtom, UrlStr, FilteredHeaders, ContentType, BodyBin),
                    case httpc:request(MethodAtom, Request, HttpOpts, Opts) of
                        {ok, {{_HttpVer, Status, ReasonPhrase}, RespHeaders, RespBody}} ->
                            RespBin = ensure_binary(RespBody),
                            HdrPairs = [[workerd_rpc_config:to_binary(K), workerd_rpc_config:to_binary(V)] || {K, V} <- RespHeaders],
                            {ok, #{
                                <<"status">> => Status,
                                <<"status_text">> => workerd_rpc_config:to_binary(ReasonPhrase),
                                <<"headers">> => HdrPairs,
                                <<"body_base64">> => base64:encode(RespBin),
                                <<"body_size">> => byte_size(RespBin),
                                <<"url">> => UrlBin,
                                <<"certificate_id">> => CertId,
                                <<"mtls">> => true
                            }};
                        {error, timeout} ->
                            {error, <<"mtls_timeout">>, <<"mTLS outbound request timed out">>};
                        {error, {failed_connect, Reason}} ->
                            Msg = iolist_to_binary(io_lib:format("mTLS connection failed: ~p", [Reason])),
                            {error, <<"mtls_connect_failed">>, Msg};
                        {error, Reason} ->
                            Msg = iolist_to_binary(io_lib:format("mTLS request failed: ~p", [Reason])),
                            {error, <<"mtls_request_failed">>, Msg}
                    end
            end
    end.

build_httpc_request(Method, UrlStr, Headers, _ContentType, _Body)
  when Method =:= get; Method =:= head ->
    {UrlStr, Headers};
build_httpc_request(Method, UrlStr, Headers, _ContentType, <<>>)
  when Method =:= delete; Method =:= options ->
    {UrlStr, Headers};
build_httpc_request(_Method, UrlStr, Headers, ContentType, BodyBin) ->
    CT = case ContentType of
        undefined -> "application/octet-stream";
        "" -> "application/octet-stream";
        Val -> Val
    end,
    {UrlStr, Headers, CT, BodyBin}.

%%%===================================================================
%%% PEM Decoding & TLS Options
%%%===================================================================

build_ssl_opts(CertEntry, Payload) ->
    CertPem = maps:get(<<"cert_pem">>, CertEntry, <<>>),
    KeyPem = maps:get(<<"key_pem">>, CertEntry, <<>>),
    CaPem = maps:get(<<"ca_pem">>, CertEntry, <<>>),
    case decode_cert_chain(CertPem) of
        {error, Code, Msg} ->
            {error, Code, Msg};
        {ok, CertDers} ->
            case decode_private_key(KeyPem) of
                {error, Code, Msg} ->
                    {error, Code, Msg};
                {ok, KeyTuple} ->
                    case build_verify_opts(CaPem, CertEntry, Payload) of
                        {error, Code, Msg} ->
                            {error, Code, Msg};
                        {ok, VerifyOpts} ->
                            SslOpts = [
                                {certs_keys, [#{cert => CertDers, key => KeyTuple}]}
                            ] ++ VerifyOpts,
                            {ok, SslOpts}
                    end
            end
    end.

decode_cert_chain(CertPem) when is_binary(CertPem), byte_size(CertPem) > 0 ->
    try public_key:pem_decode(CertPem) of
        Entries when is_list(Entries) ->
            Ders = [Der || {'Certificate', Der, not_encrypted} <- Entries],
            case Ders of
                [] ->
                    {error, <<"invalid_certificate">>, <<"cert_pem does not contain any valid PEM X.509 CERTIFICATE blocks">>};
                _ ->
                    {ok, Ders}
            end
    catch
        _:Reason ->
            Msg = iolist_to_binary(io_lib:format("Failed to decode cert_pem: ~p", [Reason])),
            {error, <<"invalid_certificate">>, Msg}
    end;
decode_cert_chain(_) ->
    {error, <<"downstream_not_configured">>, ?DOWNSTREAM_HINT}.

decode_private_key(KeyPem) when is_binary(KeyPem), byte_size(KeyPem) > 0 ->
    try public_key:pem_decode(KeyPem) of
        Entries when is_list(Entries) ->
            find_private_key_entry(Entries)
    catch
        _:Reason ->
            Msg = iolist_to_binary(io_lib:format("Failed to decode key_pem: ~p", [Reason])),
            {error, <<"invalid_private_key">>, Msg}
    end;
decode_private_key(_) ->
    {error, <<"downstream_not_configured">>, ?DOWNSTREAM_HINT}.

find_private_key_entry([]) ->
    {error, <<"invalid_private_key">>, <<"key_pem does not contain a supported unencrypted PEM private key">>};
find_private_key_entry([{Type, Der, not_encrypted} | _Rest])
  when Type =:= 'RSAPrivateKey';
       Type =:= 'ECPrivateKey';
       Type =:= 'DSAPrivateKey';
       Type =:= 'PrivateKeyInfo' ->
    {ok, {Type, Der}};
find_private_key_entry([{Type, _Der, _Cipher} | _Rest])
  when Type =:= 'RSAPrivateKey';
       Type =:= 'ECPrivateKey';
       Type =:= 'DSAPrivateKey';
       Type =:= 'PrivateKeyInfo';
       Type =:= 'EncryptedPrivateKeyInfo' ->
    {error, <<"invalid_private_key">>, <<"Encrypted private keys are not supported; provide an unencrypted PEM private key">>};
find_private_key_entry([_Other | Rest]) ->
    find_private_key_entry(Rest).

build_verify_opts(CaPem, CertEntry, Payload) ->
    SkipVerify = should_skip_verify(CertEntry, Payload),
    case SkipVerify of
        true ->
            {ok, [{verify, verify_none}]};
        false ->
            case trim_bin(CaPem) of
                <<>> ->
                    SystemCas = safe_system_cacerts(),
                    case SystemCas of
                        [] ->
                            {ok, [{verify, verify_none}]};
                        _ ->
                            {ok, [
                                {verify, verify_peer},
                                {cacerts, SystemCas},
                                {customize_hostname_check, [
                                    {match_fun, public_key:pkix_verify_hostname_match_fun(https)}
                                ]}
                            ]}
                    end;
                NonEmptyCa ->
                    case decode_cert_chain(NonEmptyCa) of
                        {ok, CaDers} ->
                            {ok, [
                                {verify, verify_peer},
                                {cacerts, CaDers},
                                {customize_hostname_check, [
                                    {match_fun, public_key:pkix_verify_hostname_match_fun(https)}
                                ]}
                            ]};
                        {error, _Code, Msg} ->
                            {error, <<"invalid_ca_certificate">>, Msg}
                    end
            end
    end.

should_skip_verify(CertEntry, Payload) ->
    case maps:find(<<"verify_peer">>, Payload) of
        {ok, false} -> true;
        {ok, <<"false">>} -> true;
        {ok, true} -> false;
        {ok, <<"true">>} -> false;
        _ ->
            case maps:find(<<"verifyPeer">>, Payload) of
                {ok, false} -> true;
                {ok, true} -> false;
                _ ->
                    maps:get(<<"insecure_skip_verify">>, CertEntry, false) =:= true orelse
                        maps:get(<<"verify_peer">>, CertEntry, true) =:= false
            end
    end.

safe_system_cacerts() ->
    try public_key:cacerts_get() of
        Cas when is_list(Cas) -> Cas;
        _ -> []
    catch
        _:_ -> []
    end.

%%%===================================================================
%%% Certificate CRUD Operations
%%%===================================================================

handle_upsert_cert(Payload) ->
    ensure_table(),
    CertId = extract_cert_id(Payload),
    case CertId of
        <<>> ->
            {error, <<"invalid_argument">>, <<"Missing required certificate_id (or id)">>};
        _ ->
            case normalize_cert_entry(CertId, Payload) of
                {ok, Entry} ->
                    case validate_cert_entry(Entry) of
                        {error, Code, Msg} ->
                            {error, Code, Msg};
                        ok ->
                            ets:insert(?CERTS_TAB, {CertId, Entry}),
                            {ok, #{
                                <<"certificate">> => sanitize_cert_metadata(Entry),
                                <<"upserted">> => true
                            }}
                    end;
                {error, Code, Msg} ->
                    {error, Code, Msg}
            end
    end.

handle_list_certs() ->
    Certs = load_all_certs(),
    Items = [sanitize_cert_metadata(Entry) || {_Id, Entry} <- lists:sort(maps:to_list(Certs))],
    {ok, #{
        <<"certificates">> => Items,
        <<"count">> => length(Items),
        <<"configured">> => Items =/= []
    }}.

handle_get_cert(Payload) ->
    CertId = extract_cert_id(Payload),
    case CertId of
        <<>> ->
            {error, <<"invalid_argument">>, <<"Missing required certificate_id (or id)">>};
        _ ->
            Certs = load_all_certs(),
            case maps:find(CertId, Certs) of
                {ok, Entry} ->
                    {ok, #{<<"certificate">> => sanitize_cert_metadata(Entry)}};
                error ->
                    {error, <<"not_found">>, <<"mTLS certificate '", CertId/binary, "' not found">>}
            end
    end.

handle_delete_cert(Payload) ->
    ensure_table(),
    CertId = extract_cert_id(Payload),
    case CertId of
        <<>> ->
            {error, <<"invalid_argument">>, <<"Missing required certificate_id (or id)">>};
        _ ->
            Existed = ets:member(?CERTS_TAB, CertId),
            true = ets:delete(?CERTS_TAB, CertId),
            {ok, #{
                <<"certificate_id">> => CertId,
                <<"deleted">> => Existed
            }}
    end.

validate_cert_entry(Entry) ->
    CertPem = maps:get(<<"cert_pem">>, Entry, <<>>),
    KeyPem = maps:get(<<"key_pem">>, Entry, <<>>),
    CaPem = maps:get(<<"ca_pem">>, Entry, <<>>),
    case decode_cert_chain(CertPem) of
        {error, Code, Msg} ->
            {error, Code, Msg};
        {ok, _} ->
            case decode_private_key(KeyPem) of
                {error, Code, Msg} ->
                    {error, Code, Msg};
                {ok, _} ->
                    case trim_bin(CaPem) of
                        <<>> -> ok;
                        NonEmptyCa ->
                            case decode_cert_chain(NonEmptyCa) of
                                {ok, _} -> ok;
                                {error, _C, Msg} -> {error, <<"invalid_ca_certificate">>, Msg}
                            end
                    end
            end
    end.

sanitize_cert_metadata(Entry) ->
    CertId = maps:get(<<"id">>, Entry, <<>>),
    CertPem = maps:get(<<"cert_pem">>, Entry, <<>>),
    CaPem = maps:get(<<"ca_pem">>, Entry, <<>>),
    Source = maps:get(<<"source">>, Entry, <<"unknown">>),
    Extra = inspect_leaf_cert(CertPem),
    Base = #{
        <<"id">> => CertId,
        <<"certificate_id">> => CertId,
        <<"source">> => Source,
        <<"has_ca">> => trim_bin(CaPem) =/= <<>>,
        <<"insecure_skip_verify">> => maps:get(<<"insecure_skip_verify">>, Entry, false) =:= true
    },
    maps:merge(Base, Extra).

inspect_leaf_cert(CertPem) ->
    case decode_cert_chain(CertPem) of
        {ok, [LeafDer | Rest]} ->
            Fp = binary_to_hex_lower(crypto:hash(sha256, LeafDer)),
            #{
                <<"fingerprint_sha256">> => Fp,
                <<"chain_length">> => 1 + length(Rest)
            };
        _ ->
            #{}
    end.

%%%===================================================================
%%% Configuration Loading (ETS + Env + BINDINGS_CONFIG_JSON)
%%%===================================================================

is_configured() ->
    maps:size(load_all_certs()) > 0.

load_all_certs() ->
    FromBindingsCfg = load_from_bindings_config(),
    FromPathEnv = load_from_path_env(),
    FromJsonEnv = load_from_json_env(),
    FromEts = load_from_ets(),
    M1 = maps:merge(FromBindingsCfg, FromPathEnv),
    M2 = maps:merge(M1, FromJsonEnv),
    maps:merge(M2, FromEts).

load_from_ets() ->
    case ets:whereis(?CERTS_TAB) of
        undefined ->
            #{};
        _ ->
            maps:from_list(ets:tab2list(?CERTS_TAB))
    end.

load_from_json_env() ->
    case getenv_non_empty("BINDING_MTLS_CERTS_JSON") of
        undefined ->
            #{};
        Raw ->
            case workerd_rpc_config:json_decode(list_to_binary(Raw)) of
                {ok, Decoded} ->
                    parse_certs_collection(Decoded, <<"env_json">>);
                _ ->
                    #{}
            end
    end.

load_from_path_env() ->
    CertPath = getenv_non_empty("BINDING_MTLS_CERT_PATH"),
    KeyPath = getenv_non_empty("BINDING_MTLS_KEY_PATH"),
    case {CertPath, KeyPath} of
        {CP, KP} when CP =/= undefined, KP =/= undefined ->
            CaPath = getenv_non_empty("BINDING_MTLS_CA_PATH"),
            CertId = case getenv_non_empty("BINDING_MTLS_CERT_ID") of
                undefined -> <<"default">>;
                IdStr -> list_to_binary(IdStr)
            end,
            Spec0 = #{
                <<"id">> => CertId,
                <<"cert_path">> => list_to_binary(CP),
                <<"key_path">> => list_to_binary(KP),
                <<"source">> => <<"env_path">>
            },
            Spec = case CaPath of
                undefined -> Spec0;
                CaP -> Spec0#{<<"ca_path">> => list_to_binary(CaP)}
            end,
            case normalize_cert_entry(CertId, Spec) of
                {ok, Entry} ->
                    #{CertId => Entry};
                _ ->
                    #{}
            end;
        _ ->
            #{}
    end.

load_from_bindings_config() ->
    Cfg = workerd_rpc_config:binding_config(<<"mtls">>),
    FromCerts = case maps:get(<<"certificates">>, Cfg, undefined) of
        undefined -> #{};
        CertsVal -> parse_certs_collection(CertsVal, <<"bindings_config">>)
    end,
    case normalize_cert_entry(<<"default">>, Cfg#{<<"source">> => <<"bindings_config">>}) of
        {ok, DefaultEntry} ->
            maps:merge(#{<<"default">> => DefaultEntry}, FromCerts);
        _ ->
            FromCerts
    end.

parse_certs_collection(Map, Source) when is_map(Map) ->
    maps:fold(
        fun(IdRaw, SpecRaw, Acc) when is_map(SpecRaw) ->
            Id = trim_bin(workerd_rpc_config:to_binary(IdRaw)),
            case Id of
                <<>> -> Acc;
                _ ->
                    case normalize_cert_entry(Id, SpecRaw#{<<"source">> => Source}) of
                        {ok, Entry} -> Acc#{Id => Entry};
                        _ -> Acc
                    end
            end;
           (_, _, Acc) ->
            Acc
        end,
        #{},
        Map
    );
parse_certs_collection(List, Source) when is_list(List) ->
    lists:foldl(
        fun(Item, Acc) when is_map(Item) ->
            Id = extract_cert_id(Item),
            case Id of
                <<>> -> Acc;
                _ ->
                    case normalize_cert_entry(Id, Item#{<<"source">> => Source}) of
                        {ok, Entry} -> Acc#{Id => Entry};
                        _ -> Acc
                    end
            end;
           (_, Acc) ->
            Acc
        end,
        #{},
        List
    );
parse_certs_collection(_, _Source) ->
    #{}.

normalize_cert_entry(CertId, RawSpec) when is_map(RawSpec) ->
    CertPemRes = resolve_pem_material(
        RawSpec,
        [<<"cert_pem">>, <<"certPem">>, <<"cert">>, <<"tls.crt">>],
        [<<"cert_path">>, <<"certPath">>]
    ),
    KeyPemRes = resolve_pem_material(
        RawSpec,
        [<<"key_pem">>, <<"keyPem">>, <<"key">>, <<"tls.key">>],
        [<<"key_path">>, <<"keyPath">>]
    ),
    CaPemRes = resolve_optional_pem_material(
        RawSpec,
        [<<"ca_pem">>, <<"caPem">>, <<"ca">>, <<"ca.crt">>],
        [<<"ca_path">>, <<"caPath">>]
    ),
    case {CertPemRes, KeyPemRes, CaPemRes} of
        {{ok, CertPem}, {ok, KeyPem}, {ok, CaPem}} ->
            SkipVerify = pick_bool(RawSpec, [<<"insecure_skip_verify">>, <<"insecureSkipVerify">>], false),
            VerifyPeer = pick_bool(RawSpec, [<<"verify_peer">>, <<"verifyPeer">>], not SkipVerify),
            Source = workerd_rpc_config:to_binary(maps:get(<<"source">>, RawSpec, <<"ets">>)),
            {ok, #{
                <<"id">> => CertId,
                <<"cert_pem">> => CertPem,
                <<"key_pem">> => KeyPem,
                <<"ca_pem">> => CaPem,
                <<"insecure_skip_verify">> => SkipVerify orelse (not VerifyPeer),
                <<"verify_peer">> => VerifyPeer,
                <<"source">> => Source
            }};
        {{error, Code, Msg}, _, _} ->
            {error, Code, Msg};
        {_, {error, Code, Msg}, _} ->
            {error, Code, Msg};
        {_, _, {error, Code, Msg}} ->
            {error, Code, Msg}
    end;
normalize_cert_entry(_, _) ->
    {error, <<"invalid_argument">>, <<"Certificate entry must be an object">>}.

resolve_pem_material(Spec, PemKeys, PathKeys) ->
    case pick_non_empty_bin(Spec, PemKeys) of
        {ok, PemBin} ->
            {ok, PemBin};
        none ->
            case pick_non_empty_bin(Spec, PathKeys) of
                {ok, PathBin} ->
                    case file:read_file(binary_to_list(PathBin)) of
                        {ok, Bin} when byte_size(Bin) > 0 ->
                            {ok, Bin};
                        {ok, <<>>} ->
                            {error, <<"downstream_not_configured">>,
                             <<"Configured mTLS PEM file is empty: ", PathBin/binary>>};
                        {error, Reason} ->
                            Msg = iolist_to_binary(io_lib:format("Failed to read mTLS PEM file ~s: ~p", [PathBin, Reason])),
                            {error, <<"downstream_not_configured">>, Msg}
                    end;
                none ->
                    {error, <<"downstream_not_configured">>, ?DOWNSTREAM_HINT}
            end
    end.

resolve_optional_pem_material(Spec, PemKeys, PathKeys) ->
    case pick_non_empty_bin(Spec, PemKeys) of
        {ok, PemBin} ->
            {ok, PemBin};
        none ->
            case pick_non_empty_bin(Spec, PathKeys) of
                {ok, PathBin} ->
                    case file:read_file(binary_to_list(PathBin)) of
                        {ok, Bin} ->
                            {ok, Bin};
                        {error, Reason} ->
                            Msg = iolist_to_binary(io_lib:format("Failed to read mTLS CA file ~s: ~p", [PathBin, Reason])),
                            {error, <<"invalid_ca_certificate">>, Msg}
                    end;
                none ->
                    {ok, <<>>}
            end
    end.

resolve_cert(<<>>, Certs) ->
    case maps:find(<<"default">>, Certs) of
        {ok, Entry} ->
            {ok, <<"default">>, Entry};
        error ->
            case maps:to_list(Certs) of
                [{OnlyId, OnlyEntry}] ->
                    {ok, OnlyId, OnlyEntry};
                _ ->
                    {error, not_configured,
                     <<"Multiple mTLS certificates are configured; specify certificate_id in the request">>}
            end
    end;
resolve_cert(RequestedId, Certs) ->
    case maps:find(RequestedId, Certs) of
        {ok, Entry} ->
            {ok, RequestedId, Entry};
        error ->
            %% If a single path-based default cert (BINDING_MTLS_CERT_PATH/KEY_PATH without explicit ID)
            %% is the only configured cert, allow using it as the default client identity.
            case {maps:size(Certs), maps:find(<<"default">>, Certs)} of
                {1, {ok, #{<<"source">> := <<"env_path">>} = Entry}} ->
                    {ok, <<"default">>, Entry};
                _ ->
                    {error, not_configured,
                     <<"mTLS certificate '", RequestedId/binary, "' is not configured. ", (?DOWNSTREAM_HINT)/binary>>}
            end
    end.

%%%===================================================================
%%% Request / Helper Utilities
%%%===================================================================

ensure_table() ->
    case ets:whereis(?CERTS_TAB) of
        undefined ->
            try ets:new(?CERTS_TAB, [named_table, public, set, {read_concurrency, true}])
            catch error:badarg -> ok
            end,
            ok;
        _ ->
            ok
    end.

extract_cert_id(Map) when is_map(Map) ->
    case pick_non_empty_bin(Map, [<<"certificate_id">>, <<"certificateId">>, <<"cert_id">>, <<"id">>]) of
        {ok, Val} -> Val;
        none -> <<>>
    end;
extract_cert_id(_) ->
    <<>>.

validate_https_url(<<>>) ->
    {error, <<"invalid_url">>, <<"Missing required 'url' for mTLS fetch">>};
validate_https_url(UrlBin) ->
    Low = string:lowercase(UrlBin),
    case Low of
        <<"https://", Rest/binary>> when byte_size(Rest) > 0 ->
            ok;
        _ ->
            {error, <<"invalid_url">>, <<"mTLS fetch requires an https:// URL">>}
    end.

parse_method(M) ->
    case string:uppercase(trim_bin(workerd_rpc_config:to_binary(M))) of
        <<>> -> {ok, get};
        <<"GET">> -> {ok, get};
        <<"HEAD">> -> {ok, head};
        <<"POST">> -> {ok, post};
        <<"PUT">> -> {ok, put};
        <<"PATCH">> -> {ok, patch};
        <<"DELETE">> -> {ok, delete};
        <<"OPTIONS">> -> {ok, options};
        Other -> {error, <<"invalid_method">>, <<"Unsupported HTTP method for mTLS fetch: ", Other/binary>>}
    end.

decode_request_body(Payload) ->
    Encoding = string:lowercase(trim_bin(maps:get(<<"body_encoding">>, Payload, <<"utf8">>))),
    case maps:find(<<"body_base64">>, Payload) of
        {ok, null} ->
            {ok, <<>>};
        {ok, undefined} ->
            {ok, <<>>};
        {ok, B64} when is_binary(B64), byte_size(B64) > 0 ->
            safe_base64_decode(B64);
        _ ->
            case maps:get(<<"body">>, Payload, undefined) of
                undefined -> {ok, <<>>};
                null -> {ok, <<>>};
                <<>> -> {ok, <<>>};
                BodyBin when is_binary(BodyBin), Encoding =:= <<"base64">> ->
                    safe_base64_decode(BodyBin);
                BodyBin when is_binary(BodyBin) ->
                    {ok, BodyBin};
                Other ->
                    {ok, workerd_rpc_config:to_binary(Other)}
            end
    end.

safe_base64_decode(Bin) ->
    try {ok, base64:decode(Bin)}
    catch _:_ -> {error, <<"invalid_body">>, <<"Invalid base64 request body">>}
    end.

parse_request_headers(Map) when is_map(Map) ->
    maps:fold(
        fun(K, V, Acc) ->
            [{binary_to_list(workerd_rpc_config:to_binary(K)),
              binary_to_list(workerd_rpc_config:to_binary(V))} | Acc]
        end,
        [],
        Map
    );
parse_request_headers(List) when is_list(List) ->
    lists:foldl(
        fun([K, V], Acc) ->
                [{binary_to_list(workerd_rpc_config:to_binary(K)),
                  binary_to_list(workerd_rpc_config:to_binary(V))} | Acc];
           (#{<<"name">> := K, <<"value">> := V}, Acc) ->
                [{binary_to_list(workerd_rpc_config:to_binary(K)),
                  binary_to_list(workerd_rpc_config:to_binary(V))} | Acc];
           (_, Acc) ->
                Acc
        end,
        [],
        List
    );
parse_request_headers(_) ->
    [].

split_content_type(Headers) ->
    lists:foldl(
        fun({K, V}, {CTAcc, RestAcc}) ->
            case string:lowercase(K) of
                "content-type" -> {V, RestAcc};
                "host" -> {CTAcc, RestAcc};
                "content-length" -> {CTAcc, RestAcc};
                _ -> {CTAcc, [{K, V} | RestAcc]}
            end
        end,
        {undefined, []},
        Headers
    ).

clamp_timeout(Ms) when Ms < 100 -> 100;
clamp_timeout(Ms) when Ms > ?MAX_TIMEOUT_MS -> ?MAX_TIMEOUT_MS;
clamp_timeout(Ms) -> Ms.

pick_non_empty_bin(_Map, []) ->
    none;
pick_non_empty_bin(Map, [K | Rest]) ->
    case maps:find(K, Map) of
        {ok, V} when is_binary(V) ->
            case trim_bin(V) of
                <<>> -> pick_non_empty_bin(Map, Rest);
                Trimmed -> {ok, Trimmed}
            end;
        {ok, V} when is_list(V), V =/= [] ->
            case trim_bin(workerd_rpc_config:to_binary(V)) of
                <<>> -> pick_non_empty_bin(Map, Rest);
                Trimmed -> {ok, Trimmed}
            end;
        _ ->
            pick_non_empty_bin(Map, Rest)
    end.

pick_bool(_Map, [], Default) ->
    Default;
pick_bool(Map, [K | Rest], Default) ->
    case maps:find(K, Map) of
        {ok, true} -> true;
        {ok, false} -> false;
        {ok, <<"true">>} -> true;
        {ok, <<"false">>} -> false;
        _ -> pick_bool(Map, Rest, Default)
    end.

getenv_non_empty(Key) ->
    case os:getenv(Key) of
        false -> undefined;
        "" -> undefined;
        Val ->
            case string:trim(Val) of
                "" -> undefined;
                Trimmed -> Trimmed
            end
    end.

trim_bin(V) when is_binary(V) ->
    string:trim(V);
trim_bin(V) ->
    string:trim(workerd_rpc_config:to_binary(V)).

ensure_binary(B) when is_binary(B) -> B;
ensure_binary(L) when is_list(L) -> iolist_to_binary(L);
ensure_binary(Other) -> workerd_rpc_config:to_binary(Other).

binary_to_hex_lower(Bin) ->
    << <<(hex_char(N div 16)), (hex_char(N rem 16))>> || <<N>> <= Bin >>.

hex_char(N) when N < 10 -> $0 + N;
hex_char(N) -> $a + (N - 10).
