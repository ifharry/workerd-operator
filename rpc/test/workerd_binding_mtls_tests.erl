-module(workerd_binding_mtls_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").

mtls_binding_test_() ->
    {setup,
     fun setup/0,
     fun teardown/1,
     fun(Ctx) ->
         [
             {"auto-discovery, info/0 & catalog metadata",
              fun() -> test_autodiscovery_and_catalog(Ctx) end},
             {"unconfigured binding returns HTTP 412 downstream_not_configured",
              fun() -> test_unconfigured_returns_412(Ctx) end},
             {"BINDING_MTLS_ENABLED=false returns HTTP 403 binding_disabled",
              fun() -> test_disabled_returns_403(Ctx) end},
             {"real mutual-TLS GET & POST via BINDING_MTLS_CERTS_JSON map",
              fun() -> test_mtls_fetch_via_certs_json(Ctx) end},
             {"real mutual-TLS fetch via BINDING_MTLS_CERT_PATH and KEY_PATH",
              fun() -> test_mtls_fetch_via_cert_paths(Ctx) end},
             {"untrusted client certificate fails mutual-TLS handshake",
              fun() -> test_untrusted_client_cert_rejected(Ctx) end},
             {"certificate management ops (upsert/list/get/delete) & URL validation",
              fun() -> test_cert_management_and_validation(Ctx) end}
         ]
     end}.

%%%===================================================================
%%% Setup & Teardown (Real Local Erlang mTLS Server + Generated PKI)
%%%===================================================================

setup() ->
    clear_mtls_env(),
    _ = application:load(workerd_rpc),
    application:set_env(workerd_rpc, tcp_port, 0),
    application:set_env(workerd_rpc, http_port, 0),
    application:set_env(workerd_rpc, auth_token, <<>>),
    application:set_env(workerd_rpc, federation_peers, []),
    {ok, _} = application:ensure_all_started(workerd_rpc),
    {ok, _} = workerd_native_bindings:refresh(),

    Pki = generate_test_pki(),
    {ServerPid, TlsPort} = start_mtls_echo_server(Pki),
    #{
        http_port => workerd_rpc_http:port(),
        tls_port => TlsPort,
        server_pid => ServerPid,
        pki => Pki
    }.

teardown(#{server_pid := ServerPid, pki := #{dir := Dir}}) ->
    clear_mtls_env(),
    clear_ets_certs(),
    stop_mtls_server(ServerPid),
    _ = file:del_dir_r(Dir),
    application:stop(workerd_rpc),
    ok.

%%%===================================================================
%%% Tests
%%%===================================================================

test_autodiscovery_and_catalog(_Ctx) ->
    clear_mtls_env(),
    clear_ets_certs(),
    Info = workerd_binding_mtls:info(),
    ?assertEqual(<<"mtls">>, maps:get(key, Info)),
    ?assertEqual([<<"mtls_certificate">>], maps:get(wrangler_types, Info)),
    ?assertEqual(true, maps:get(requires_downstream, Info)),
    ?assertEqual(false, maps:get(downstream_configured, Info)),
    ?assertEqual(<<"k8s_tls_secrets">>, maps:get(downstream_provider, Info)),
    ?assertNotEqual(<<>>, maps:get(downstream_hint, Info)),

    {ok, Entry} = workerd_native_bindings:get_binding(<<"mtls">>),
    ?assertEqual(true, maps:get(<<"implemented">>, Entry)),
    ?assertEqual(<<"mtls_certificate">>, maps:get(<<"wrangler_type">>, Entry)),
    ?assertEqual(true, maps:get(<<"requires_downstream">>, Entry)),
    ?assertEqual(false, maps:get(<<"downstream_configured">>, Entry)),
    ?assertEqual(<<"k8s_tls_secrets">>, maps:get(<<"downstream_provider">>, Entry)),
    ?assertEqual(0, maps:get(<<"resource_count">>, Entry)),
    ?assert(lists:member(<<"fetch">>, maps:get(<<"methods">>, Entry))),

    %% Also lookup by Wrangler type
    {ok, ByType} = workerd_native_bindings:get_binding(<<"mtls_certificate">>),
    ?assertEqual(<<"mtls">>, maps:get(<<"key">>, ByType)).

test_unconfigured_returns_412(#{http_port := HttpPort, tls_port := TlsPort}) ->
    clear_mtls_env(),
    clear_ets_certs(),
    Url = mtls_url(TlsPort, "/unconfigured"),

    %% 1. Zero certs configured -> HTTP 412 downstream_not_configured
    {412, Resp1} = http_post_json(HttpPort, "/rpc/v1/native/mtls/fetch", #{
        <<"certificate_id">> => <<"origin-cert-1">>,
        <<"url">> => Url
    }),
    ?assertEqual(false, maps:get(<<"ok">>, Resp1)),
    Err1 = maps:get(<<"error">>, Resp1),
    ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, Err1)),
    ?assertNotEqual(<<>>, maps:get(<<"message">>, Err1)),

    %% 2. Direct invoke also returns downstream_not_configured
    {error, <<"downstream_not_configured">>, _} =
        workerd_native_bindings:invoke(<<"mtls">>, <<"fetch">>, #{
            <<"certificate_id">> => <<"origin-cert-1">>,
            <<"url">> => Url
        }, #{}),

    %% 3. Partial entry (cert_pem without key_pem) -> still unconfigured (HTTP 412)
    PartialJson = workerd_rpc_config:json_encode(#{
        <<"partial-cert">> => #{<<"cert_pem">> => <<"-----BEGIN CERTIFICATE-----\nFAKE\n-----END CERTIFICATE-----">>}
    }),
    true = os:putenv("BINDING_MTLS_CERTS_JSON", binary_to_list(PartialJson)),
    try
        {412, Resp2} = http_post_json(HttpPort, "/rpc/v1/native/mtls/fetch", #{
            <<"certificate_id">> => <<"partial-cert">>,
            <<"url">> => Url
        }),
        ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, Resp2)))
    after
        clear_mtls_env()
    end.

test_disabled_returns_403(#{http_port := HttpPort, tls_port := TlsPort}) ->
    clear_mtls_env(),
    true = os:putenv("BINDING_MTLS_ENABLED", "false"),
    try
        {403, Resp} = http_post_json(HttpPort, "/rpc/v1/native/mtls/fetch", #{
            <<"certificate_id">> => <<"origin-cert-1">>,
            <<"url">> => mtls_url(TlsPort, "/blocked")
        }),
        ?assertEqual(false, maps:get(<<"ok">>, Resp)),
        ?assertEqual(<<"binding_disabled">>, maps:get(<<"code">>, maps:get(<<"error">>, Resp)))
    after
        clear_mtls_env()
    end.

test_mtls_fetch_via_certs_json(#{http_port := HttpPort, tls_port := TlsPort, pki := Pki}) ->
    clear_mtls_env(),
    clear_ets_certs(),
    #{ca_pem := CaPem, client_cert_pem := ClientCertPem, client_key_pem := ClientKeyPem} = Pki,
    CertsJson = workerd_rpc_config:json_encode(#{
        <<"origin-cert-1">> => #{
            <<"cert_pem">> => ClientCertPem,
            <<"key_pem">> => ClientKeyPem,
            <<"ca_pem">> => CaPem
        }
    }),
    true = os:putenv("BINDING_MTLS_CERTS_JSON", binary_to_list(CertsJson)),
    try
        %% Catalog now reports downstream_configured = true and resource_count = 1
        {ok, Entry} = workerd_native_bindings:get_binding(<<"mtls">>),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, Entry)),
        ?assertEqual(1, maps:get(<<"resource_count">>, Entry)),

        %% 1. Real mTLS GET with custom header
        {200, GetResp} = http_post_json(HttpPort, "/rpc/v1/native/mtls/fetch", #{
            <<"certificate_id">> => <<"origin-cert-1">>,
            <<"url">> => mtls_url(TlsPort, "/v1/orders?limit=5"),
            <<"method">> => <<"GET">>,
            <<"headers">> => #{<<"X-Trace-Id">> => <<"trace-mtls-123">>}
        }),
        ?assertEqual(true, maps:get(<<"ok">>, GetResp)),
        GetRes = maps:get(<<"result">>, GetResp),
        ?assertEqual(200, maps:get(<<"status">>, GetRes)),
        ?assertEqual(<<"origin-cert-1">>, maps:get(<<"certificate_id">>, GetRes)),
        ?assertEqual(true, maps:get(<<"mtls">>, GetRes)),
        GetBodyBin = base64:decode(maps:get(<<"body_base64">>, GetRes)),
        {ok, Echo1} = workerd_rpc_config:json_decode(GetBodyBin),
        ?assertEqual(<<"GET">>, maps:get(<<"method">>, Echo1)),
        ?assertEqual(<<"/v1/orders?limit=5">>, maps:get(<<"path">>, Echo1)),
        ?assertEqual(<<"workerd-mtls-client">>, maps:get(<<"client_cn">>, Echo1)),
        ?assertEqual(true, maps:get(<<"mtls_verified">>, Echo1)),
        ?assertEqual(<<"trace-mtls-123">>, maps:get(<<"x-trace-id">>, maps:get(<<"headers">>, Echo1))),

        %% 2. Real mTLS POST with base64-encoded JSON body
        PayloadBin = <<"{\"amount\":4200,\"currency\":\"USD\"}">>,
        {200, PostResp} = http_post_json(HttpPort, "/rpc/v1/native/mtls/fetch", #{
            <<"certificate_id">> => <<"origin-cert-1">>,
            <<"url">> => mtls_url(TlsPort, "/v1/charge"),
            <<"method">> => <<"POST">>,
            <<"headers">> => [[<<"content-type">>, <<"application/json">>]],
            <<"body">> => base64:encode(PayloadBin),
            <<"body_encoding">> => <<"base64">>
        }),
        ?assertEqual(true, maps:get(<<"ok">>, PostResp)),
        PostRes = maps:get(<<"result">>, PostResp),
        ?assertEqual(200, maps:get(<<"status">>, PostRes)),
        {ok, Echo2} = workerd_rpc_config:json_decode(base64:decode(maps:get(<<"body_base64">>, PostRes))),
        ?assertEqual(<<"POST">>, maps:get(<<"method">>, Echo2)),
        ?assertEqual(<<"/v1/charge">>, maps:get(<<"path">>, Echo2)),
        ?assertEqual(PayloadBin, maps:get(<<"body">>, Echo2)),
        ?assertEqual(<<"workerd-mtls-client">>, maps:get(<<"client_cn">>, Echo2)),

        %% 3. Requesting an unknown certificate_id returns HTTP 412 downstream_not_configured
        {412, MissingResp} = http_post_json(HttpPort, "/rpc/v1/native/mtls/fetch", #{
            <<"certificate_id">> => <<"nonexistent-cert">>,
            <<"url">> => mtls_url(TlsPort, "/v1/ping")
        }),
        ?assertEqual(<<"downstream_not_configured">>, maps:get(<<"code">>, maps:get(<<"error">>, MissingResp)))
    after
        clear_mtls_env()
    end.

test_mtls_fetch_via_cert_paths(#{http_port := HttpPort, tls_port := TlsPort, pki := Pki}) ->
    clear_mtls_env(),
    clear_ets_certs(),
    #{ca_path := CaPath, client_cert_path := CertPath, client_key_path := KeyPath} = Pki,
    true = os:putenv("BINDING_MTLS_CERT_PATH", CertPath),
    true = os:putenv("BINDING_MTLS_KEY_PATH", KeyPath),
    true = os:putenv("BINDING_MTLS_CA_PATH", CaPath),
    try
        {ok, Entry} = workerd_native_bindings:get_binding(<<"mtls">>),
        ?assertEqual(true, maps:get(<<"downstream_configured">>, Entry)),

        {200, Resp} = http_post_json(HttpPort, "/rpc/v1/native/mtls/fetch", #{
            <<"url">> => mtls_url(TlsPort, "/path-based-cert")
        }),
        ?assertEqual(true, maps:get(<<"ok">>, Resp)),
        Res = maps:get(<<"result">>, Resp),
        ?assertEqual(200, maps:get(<<"status">>, Res)),
        ?assertEqual(<<"default">>, maps:get(<<"certificate_id">>, Res)),
        {ok, Echo} = workerd_rpc_config:json_decode(base64:decode(maps:get(<<"body_base64">>, Res))),
        ?assertEqual(<<"workerd-mtls-client">>, maps:get(<<"client_cn">>, Echo)),
        ?assertEqual(<<"/path-based-cert">>, maps:get(<<"path">>, Echo))
    after
        clear_mtls_env()
    end.

test_untrusted_client_cert_rejected(#{http_port := HttpPort, tls_port := TlsPort, pki := Pki}) ->
    clear_mtls_env(),
    clear_ets_certs(),
    #{ca_pem := CaPem, untrusted_cert_pem := BadCertPem, untrusted_key_pem := BadKeyPem} = Pki,
    CertsJson = workerd_rpc_config:json_encode(#{
        <<"bad-client">> => #{
            <<"cert_pem">> => BadCertPem,
            <<"key_pem">> => BadKeyPem,
            <<"ca_pem">> => CaPem
        }
    }),
    true = os:putenv("BINDING_MTLS_CERTS_JSON", binary_to_list(CertsJson)),
    try
        {Status, Resp} = http_post_json(HttpPort, "/rpc/v1/native/mtls/fetch", #{
            <<"certificate_id">> => <<"bad-client">>,
            <<"url">> => mtls_url(TlsPort, "/should-fail")
        }),
        ?assertEqual(400, Status),
        ?assertEqual(false, maps:get(<<"ok">>, Resp)),
        Code = maps:get(<<"code">>, maps:get(<<"error">>, Resp)),
        ?assert(Code =:= <<"mtls_connect_failed">> orelse Code =:= <<"mtls_request_failed">>)
    after
        clear_mtls_env()
    end.

test_cert_management_and_validation(#{http_port := HttpPort, tls_port := TlsPort, pki := Pki}) ->
    clear_mtls_env(),
    clear_ets_certs(),
    #{ca_pem := CaPem, client_cert_pem := ClientCertPem, client_key_pem := ClientKeyPem} = Pki,
    try
        %% Invalid PEM rejected on upsert_cert
        {400, BadUpsert} = http_post_json(HttpPort, "/rpc/v1/native/mtls/upsert_cert", #{
            <<"certificate_id">> => <<"invalid-1">>,
            <<"cert_pem">> => <<"not-a-pem">>,
            <<"key_pem">> => ClientKeyPem
        }),
        ?assertEqual(<<"invalid_certificate">>, maps:get(<<"code">>, maps:get(<<"error">>, BadUpsert))),

        %% Valid upsert_cert succeeds and never leaks key_pem
        {200, UpsertResp} = http_post_json(HttpPort, "/rpc/v1/native/mtls/upsert_cert", #{
            <<"certificate_id">> => <<"runtime-cert">>,
            <<"cert_pem">> => ClientCertPem,
            <<"key_pem">> => ClientKeyPem,
            <<"ca_pem">> => CaPem
        }),
        ?assertEqual(true, maps:get(<<"ok">>, UpsertResp)),
        CertMeta = maps:get(<<"certificate">>, maps:get(<<"result">>, UpsertResp)),
        ?assertEqual(<<"runtime-cert">>, maps:get(<<"certificate_id">>, CertMeta)),
        ?assertEqual(false, maps:is_key(<<"key_pem">>, CertMeta)),
        ?assertEqual(64, byte_size(maps:get(<<"fingerprint_sha256">>, CertMeta))),
        ?assertEqual(true, maps:get(<<"has_ca">>, CertMeta)),

        %% list_certs & get_cert
        {200, ListResp} = http_post_json(HttpPort, "/rpc/v1/native/mtls/list_certs", #{}),
        ?assertEqual(1, maps:get(<<"count">>, maps:get(<<"result">>, ListResp))),

        {200, GetResp} = http_post_json(HttpPort, "/rpc/v1/native/mtls/get_cert", #{
            <<"certificate_id">> => <<"runtime-cert">>
        }),
        ?assertEqual(<<"runtime-cert">>, maps:get(<<"id">>, maps:get(<<"certificate">>, maps:get(<<"result">>, GetResp)))),

        %% Non-HTTPS URL rejected with 400 invalid_url
        {400, BadUrlResp} = http_post_json(HttpPort, "/rpc/v1/native/mtls/fetch", #{
            <<"certificate_id">> => <<"runtime-cert">>,
            <<"url">> => <<"http://127.0.0.1:80/plain-http">>
        }),
        ?assertEqual(<<"invalid_url">>, maps:get(<<"code">>, maps:get(<<"error">>, BadUrlResp))),

        %% Real fetch works with runtime-upserted cert
        {200, FetchResp} = http_post_json(HttpPort, "/rpc/v1/native/mtls/fetch", #{
            <<"certificate_id">> => <<"runtime-cert">>,
            <<"url">> => mtls_url(TlsPort, "/ets-cert")
        }),
        ?assertEqual(200, maps:get(<<"status">>, maps:get(<<"result">>, FetchResp))),

        %% delete_cert removes it and subsequent get_cert returns 404
        {200, DelResp} = http_post_json(HttpPort, "/rpc/v1/native/mtls/delete_cert", #{
            <<"certificate_id">> => <<"runtime-cert">>
        }),
        ?assertEqual(true, maps:get(<<"deleted">>, maps:get(<<"result">>, DelResp))),

        {404, MissingGet} = http_post_json(HttpPort, "/rpc/v1/native/mtls/get_cert", #{
            <<"certificate_id">> => <<"runtime-cert">>
        }),
        ?assertEqual(<<"not_found">>, maps:get(<<"code">>, maps:get(<<"error">>, MissingGet)))
    after
        clear_ets_certs(),
        clear_mtls_env()
    end.

%%%===================================================================
%%% Real Local Erlang :ssl Mutual-TLS Echo Server
%%%===================================================================

start_mtls_echo_server(#{ca_pem := CaPem, server_cert_pem := SrvCertPem, server_key_pem := SrvKeyPem}) ->
    [{'Certificate', CaDer, not_encrypted}] = public_key:pem_decode(CaPem),
    [{'Certificate', SrvDer, not_encrypted}] = public_key:pem_decode(SrvCertPem),
    [{KeyType, KeyDer, not_encrypted}] = public_key:pem_decode(SrvKeyPem),
    ListenOpts = [
        binary,
        {packet, raw},
        {active, false},
        {reuseaddr, true},
        {ip, {127, 0, 0, 1}},
        {certs_keys, [#{cert => [SrvDer], key => {KeyType, KeyDer}}]},
        {cacerts, [CaDer]},
        {verify, verify_peer},
        {fail_if_no_peer_cert, true}
    ],
    {ok, LSock} = ssl:listen(0, ListenOpts),
    {ok, {_Ip, Port}} = ssl:sockname(LSock),
    Pid = spawn_link(fun() -> mtls_accept_loop(LSock) end),
    {Pid, Port}.

stop_mtls_server(Pid) ->
    unlink(Pid),
    exit(Pid, shutdown),
    ok.

mtls_accept_loop(LSock) ->
    case ssl:transport_accept(LSock, 500) of
        {ok, TransportSock} ->
            spawn(fun() -> handle_mtls_conn(TransportSock) end),
            mtls_accept_loop(LSock);
        {error, timeout} ->
            mtls_accept_loop(LSock);
        {error, closed} ->
            ok;
        {error, _} ->
            mtls_accept_loop(LSock)
    end.

handle_mtls_conn(TransportSock) ->
    case ssl:handshake(TransportSock, 5000) of
        {ok, TlsSock} ->
            try
                ClientCN = case ssl:peercert(TlsSock) of
                    {ok, PeerDer} -> extract_cert_cn(PeerDer);
                    _ -> <<>>
                end,
                case recv_http_request(TlsSock, <<>>) of
                    {ok, Method, Path, Headers, Body} ->
                        RespJson = workerd_rpc_config:json_encode(#{
                            <<"method">> => Method,
                            <<"path">> => Path,
                            <<"headers">> => Headers,
                            <<"body">> => Body,
                            <<"client_cn">> => ClientCN,
                            <<"mtls_verified">> => ClientCN =/= <<>>
                        }),
                        HttpResp = iolist_to_binary([
                            <<"HTTP/1.1 200 OK\r\n">>,
                            <<"Content-Type: application/json\r\n">>,
                            <<"X-MTLS-Peer-CN: ">>, ClientCN, <<"\r\n">>,
                            <<"Content-Length: ">>, integer_to_binary(byte_size(RespJson)), <<"\r\n">>,
                            <<"Connection: close\r\n\r\n">>,
                            RespJson
                        ]),
                        _ = ssl:send(TlsSock, HttpResp);
                    _ ->
                        ok
                end
            after
                ssl:close(TlsSock)
            end;
        {error, _Reason} ->
            _ = ssl:close(TransportSock),
            ok
    end.

recv_http_request(Sock, Acc) ->
    case binary:split(Acc, <<"\r\n\r\n">>) of
        [Head, Rest] ->
            Lines = binary:split(Head, <<"\r\n">>, [global]),
            [ReqLine | HdrLines] = Lines,
            [Method, Path | _] = binary:split(ReqLine, <<" ">>, [global]),
            Headers = parse_http_headers(HdrLines, #{}),
            ContentLen = workerd_rpc_config:to_integer(maps:get(<<"content-length">>, Headers, <<"0">>), 0),
            Body = recv_exact_body(Sock, Rest, ContentLen),
            {ok, Method, Path, Headers, Body};
        [_Incomplete] ->
            case ssl:recv(Sock, 0, 3000) of
                {ok, Chunk} -> recv_http_request(Sock, <<Acc/binary, Chunk/binary>>);
                {error, Reason} -> {error, Reason}
            end
    end.

recv_exact_body(_Sock, Buf, Len) when byte_size(Buf) >= Len ->
    binary:part(Buf, 0, Len);
recv_exact_body(Sock, Buf, Len) ->
    case ssl:recv(Sock, 0, 3000) of
        {ok, Chunk} -> recv_exact_body(Sock, <<Buf/binary, Chunk/binary>>, Len);
        _ -> Buf
    end.

parse_http_headers([], Acc) ->
    Acc;
parse_http_headers([Line | Rest], Acc) ->
    case binary:split(Line, <<":">>) of
        [K, V] ->
            parse_http_headers(Rest, Acc#{string:lowercase(string:trim(K)) => string:trim(V)});
        _ ->
            parse_http_headers(Rest, Acc)
    end.

extract_cert_cn(Der) ->
    try
        #'OTPCertificate'{tbsCertificate = #'OTPTBSCertificate'{subject = {rdnSequence, RDNSeq}}} =
            public_key:pkix_decode_cert(Der, otp),
        find_cn_in_rdn(lists:flatten(RDNSeq))
    catch
        _:_ -> <<>>
    end.

find_cn_in_rdn([]) ->
    <<>>;
find_cn_in_rdn([#'AttributeTypeAndValue'{type = ?'id-at-commonName', value = Val} | _]) ->
    unwrap_asn1_string(Val);
find_cn_in_rdn([_ | Rest]) ->
    find_cn_in_rdn(Rest).

unwrap_asn1_string({_Tag, Str}) when is_list(Str) -> list_to_binary(Str);
unwrap_asn1_string({_Tag, Bin}) when is_binary(Bin) -> Bin;
unwrap_asn1_string(Str) when is_list(Str) -> list_to_binary(Str);
unwrap_asn1_string(Bin) when is_binary(Bin) -> Bin;
unwrap_asn1_string(_) -> <<>>.

%%%===================================================================
%%% Test PKI Generation via OpenSSL
%%%===================================================================

generate_test_pki() ->
    Dir = lists:flatten(io_lib:format("/tmp/workerd_mtls_test_~p", [erlang:unique_integer([positive])])),
    ok = filelib:ensure_dir(filename:join(Dir, "placeholder")),

    CaKey = filename:join(Dir, "ca.key"),
    CaCert = filename:join(Dir, "ca.crt"),
    SrvKey = filename:join(Dir, "server.key"),
    SrvCsr = filename:join(Dir, "server.csr"),
    SrvCert = filename:join(Dir, "server.crt"),
    SrvExt = filename:join(Dir, "server.ext"),
    CliKey = filename:join(Dir, "client.key"),
    CliCsr = filename:join(Dir, "client.csr"),
    CliCert = filename:join(Dir, "client.crt"),
    CliExt = filename:join(Dir, "client.ext"),
    BadKey = filename:join(Dir, "untrusted.key"),
    BadCert = filename:join(Dir, "untrusted.crt"),

    ok = file:write_file(SrvExt,
        <<"basicConstraints=CA:FALSE\n"
          "keyUsage=digitalSignature,keyEncipherment\n"
          "extendedKeyUsage=serverAuth\n"
          "subjectAltName=DNS:localhost,IP:127.0.0.1\n">>),
    ok = file:write_file(CliExt,
        <<"basicConstraints=CA:FALSE\n"
          "keyUsage=digitalSignature,keyEncipherment\n"
          "extendedKeyUsage=clientAuth\n">>),

    %% 1. Test CA
    ok = run_cmd(io_lib:format(
        "openssl req -x509 -newkey rsa:2048 -nodes -keyout ~s -out ~s -days 1 -subj '/CN=workerd-test-ca' 2>/dev/null",
        [CaKey, CaCert])),
    %% 2. Server cert signed by CA (with SAN IP:127.0.0.1, DNS:localhost)
    ok = run_cmd(io_lib:format(
        "openssl req -newkey rsa:2048 -nodes -keyout ~s -out ~s -subj '/CN=localhost' 2>/dev/null",
        [SrvKey, SrvCsr])),
    ok = run_cmd(io_lib:format(
        "openssl x509 -req -in ~s -CA ~s -CAkey ~s -CAcreateserial -out ~s -days 1 -extfile ~s 2>/dev/null",
        [SrvCsr, CaCert, CaKey, SrvCert, SrvExt])),
    %% 3. Valid Client cert signed by CA
    ok = run_cmd(io_lib:format(
        "openssl req -newkey rsa:2048 -nodes -keyout ~s -out ~s -subj '/CN=workerd-mtls-client' 2>/dev/null",
        [CliKey, CliCsr])),
    ok = run_cmd(io_lib:format(
        "openssl x509 -req -in ~s -CA ~s -CAkey ~s -CAcreateserial -out ~s -days 1 -extfile ~s 2>/dev/null",
        [CliCsr, CaCert, CaKey, CliCert, CliExt])),
    %% 4. Untrusted self-signed Client cert (NOT signed by CA)
    ok = run_cmd(io_lib:format(
        "openssl req -x509 -newkey rsa:2048 -nodes -keyout ~s -out ~s -days 1 -subj '/CN=untrusted-client' 2>/dev/null",
        [BadKey, BadCert])),

    {ok, CaPem} = file:read_file(CaCert),
    {ok, SrvCertPem} = file:read_file(SrvCert),
    {ok, SrvKeyPem} = file:read_file(SrvKey),
    {ok, CliCertPem} = file:read_file(CliCert),
    {ok, CliKeyPem} = file:read_file(CliKey),
    {ok, BadCertPem} = file:read_file(BadCert),
    {ok, BadKeyPem} = file:read_file(BadKey),

    #{
        dir => Dir,
        ca_path => CaCert,
        client_cert_path => CliCert,
        client_key_path => CliKey,
        ca_pem => CaPem,
        server_cert_pem => SrvCertPem,
        server_key_pem => SrvKeyPem,
        client_cert_pem => CliCertPem,
        client_key_pem => CliKeyPem,
        untrusted_cert_pem => BadCertPem,
        untrusted_key_pem => BadKeyPem
    }.

run_cmd(CmdIoList) ->
    Cmd = lists:flatten(CmdIoList),
    Out = os:cmd(Cmd ++ " && echo __OK__"),
    case string:find(Out, "__OK__") of
        nomatch -> error({openssl_failed, Cmd, Out});
        _ -> ok
    end.

%%%===================================================================
%%% Helpers
%%%===================================================================

mtls_url(Port, Path) ->
    iolist_to_binary(io_lib:format("https://127.0.0.1:~p~s", [Port, Path])).

http_post_json(Port, Path, PayloadMap) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    Body = workerd_rpc_config:json_encode(PayloadMap),
    {ok, {{_, Status, _}, _, RespBody}} =
        httpc:request(post, {Url, [], "application/json", Body}, [{timeout, 10000}], [{body_format, binary}]),
    {ok, Decoded} = workerd_rpc_config:json_decode(RespBody),
    {Status, Decoded}.

clear_mtls_env() ->
    _ = os:unsetenv("BINDING_MTLS_ENABLED"),
    _ = os:unsetenv("BINDING_MTLS_CERTS_JSON"),
    _ = os:unsetenv("BINDING_MTLS_CERT_PATH"),
    _ = os:unsetenv("BINDING_MTLS_KEY_PATH"),
    _ = os:unsetenv("BINDING_MTLS_CA_PATH"),
    _ = os:unsetenv("BINDING_MTLS_CERT_ID"),
    _ = os:unsetenv("BINDINGS_CONFIG_JSON"),
    ok.

clear_ets_certs() ->
    case ets:whereis(workerd_binding_mtls_certs) of
        undefined -> ok;
        _ -> ets:delete_all_objects(workerd_binding_mtls_certs), ok
    end.
