// cspell:words alpn keepalive
#[path = "common/cli_server.rs"]
mod cli_server;
#[allow(dead_code)]
mod common;
#[path = "common/h2_client.rs"]
mod h2_client;
#[path = "common/outer.rs"]
mod outer;
#[path = "common/process.rs"]
mod process;

use std::{sync::Arc, time::Duration};

#[path = "common/private_root.rs"]
mod private_root;
#[path = "common/tls_proxy.rs"]
mod tls;
#[path = "common/tls_config.rs"]
mod tls_config;
use common::{headers, message};
use outer::{TRANSPORTS, Transport};
use rustls::pki_types::ServerName;
use tls::{LIMIT, connect_tunnel, instance_client_config, proxy, tls_client};
use tls_config::fixture_certificate;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    sync::oneshot,
    time::timeout,
};
use tokio_rustls::{TlsAcceptor, TlsConnector};

/// Decode one fixture response chunk, returning None at the end of its body.
async fn response_chunk(reader: &mut (impl tokio::io::AsyncBufRead + Unpin)) -> Option<Vec<u8>> {
    use tokio::io::AsyncBufReadExt;
    let mut line = String::new();
    reader.read_line(&mut line).await.unwrap();
    let size = usize::from_str_radix(line.trim_end(), 16).unwrap();
    let mut bytes = vec![0; size];
    reader.read_exact(&mut bytes).await.unwrap();
    let mut crlf = [0; 2];
    reader.read_exact(&mut crlf).await.unwrap();
    assert_eq!(&crlf, b"\r\n");
    (size != 0).then_some(bytes)
}

#[tokio::test]
async fn selected_h1_and_h2_connect_preserve_native_payload_and_stream_sse() {
    for transport in TRANSPORTS {
        selected_exchange(transport).await;
    }
}

async fn selected_exchange(transport: Transport) {
    let Some(directory) = private_root::trusted_root() else {
        return;
    };
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target = listener.local_addr().unwrap();
    let (config, root) = fixture_certificate("localhost");
    let (partial, observed) = oneshot::channel();
    let (continue_send, continue_recv) = oneshot::channel();
    let upstream = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let mut socket = TlsAcceptor::from(config).accept(socket).await.unwrap();
        assert_eq!(
            socket.get_ref().1.alpn_protocol(),
            Some(b"http/1.1".as_slice()),
            "{transport:?}"
        );
        let head = headers(&mut socket).await;
        assert!(
            head.starts_with("POST /messages?q=1 HTTP/1.1"),
            "{transport:?}: {head}"
        );
        assert!(
            head.contains("authorization: Bearer native-fixture\r\n"),
            "{transport:?}: {head}"
        );
        assert!(
            head.contains("content-type: application/json"),
            "{transport:?}: {head}"
        );
        assert!(
            head.contains(&format!("host: localhost:{}\r\n", target.port())),
            "{transport:?}: {head}"
        );
        for absent in [
            "proxy-authorization",
            "proxy-connection",
            "x-hop",
            "upgrade",
            "connection:",
        ] {
            assert!(!head.contains(absent), "{transport:?}: {head}");
        }
        let mut body = [0; 24];
        socket.read_exact(&mut body[..8]).await.unwrap();
        partial.send(()).unwrap();
        socket.read_exact(&mut body[8..]).await.unwrap();
        assert_eq!(&body, br#"{"model":"native-model"}"#, "{transport:?}");
        socket.write_all(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: text/event-stream\r\nConnection: x-up-hop\r\nX-Up-Hop: remove\r\n\r\n9\r\ndata: 1\n\n\r\n").await.unwrap();
        continue_recv.await.unwrap();
        socket
            .write_all(b"9\r\ndata: 2\n\n\r\n0\r\n\r\n")
            .await
            .unwrap();
        socket.shutdown().await.unwrap();
    });
    let (_child, address) = proxy(&directory, target, Some(&root));
    let (socket, guards) =
        outer::connect(address, &format!("localhost:{}", target.port()), transport).await;
    let mut client = tls_client(&directory, socket, "localhost").await.unwrap();
    assert_eq!(
        client.get_ref().1.alpn_protocol(),
        Some(b"http/1.1".as_slice()),
        "{transport:?}"
    );
    client.write_all(format!("POST https://localhost:{}/messages?q=1 HTTP/1.1\r\nHost: LOCALHOST:{}\r\nAuthorization: Bearer native-fixture\r\nContent-Type: application/json\r\nContent-Length: 24\r\nConnection: host, x-hop\r\nX-Hop: remove\r\nProxy-Authorization: Basic fixture\r\nProxy-Connection: keep-alive\r\n\r\n", target.port(), target.port()).as_bytes()).await.unwrap();
    let payload = br#"{"model":"native-model"}"#;
    client.write_all(&payload[..8]).await.unwrap();
    timeout(LIMIT, observed)
        .await
        .expect("stream partial upload")
        .unwrap();
    client.write_all(&payload[8..]).await.unwrap();
    let head = headers(&mut client).await;
    assert!(head.starts_with("HTTP/1.1 200"), "{transport:?}: {head}");
    assert!(
        head.contains("content-type: text/event-stream"),
        "{transport:?}: {head}"
    );
    assert!(!head.contains("x-up-hop"), "{transport:?}: {head}");
    let mut client = tokio::io::BufReader::new(client);
    timeout(LIMIT, async {
        let mut first = Vec::new();
        while first.len() < b"data: 1\n\n".len() {
            first.extend(response_chunk(&mut client).await.expect("first event"));
        }
        assert_eq!(first, b"data: 1\n\n", "{transport:?}");
        continue_send.send(()).unwrap();
        let mut rest = Vec::new();
        while let Some(chunk) = response_chunk(&mut client).await {
            rest.extend(chunk);
        }
        assert_eq!(rest, b"data: 2\n\n", "{transport:?}");
    })
    .await
    .expect("stream events before deadline");
    upstream.await.unwrap();
    drop(client);
    drop(guards);
}

#[tokio::test]
async fn sni_mismatch_and_plaintext_never_connect_to_the_selected_upstream() {
    let Some(directory) = private_root::trusted_root() else {
        return;
    };
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target = listener.local_addr().unwrap();
    let (_, root) = fixture_certificate("localhost");
    let (_child, address) = proxy(&directory, target, Some(&root));
    for transport in TRANSPORTS {
        let (socket, _guards) =
            outer::connect(address, &format!("localhost:{}", target.port()), transport).await;
        assert!(
            tls_client(&directory, socket, "wrong.test").await.is_err(),
            "{transport:?}"
        );
    }

    let mut socket = connect_tunnel(address, &format!("localhost:{}", target.port())).await;
    socket
        .write_all(b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
        .await
        .unwrap();
    let mut alert = Vec::new();
    let _ = timeout(LIMIT, socket.read_to_end(&mut alert))
        .await
        .unwrap();
    assert!(
        alert.is_empty() || alert[0] == 21,
        "plaintext was not rejected with a TLS alert"
    );
    let socket = connect_tunnel(address, &format!("localhost:{}", target.port())).await;
    let mut config = (*instance_client_config(&directory)).clone();
    config.enable_sni = false;
    assert!(
        timeout(
            LIMIT,
            TlsConnector::from(Arc::new(config))
                .connect(ServerName::try_from("localhost").unwrap(), socket)
        )
        .await
        .unwrap()
        .is_err()
    );

    assert!(
        timeout(Duration::from_millis(100), listener.accept())
            .await
            .is_err()
    );
}

#[tokio::test]
async fn root_dotted_connect_name_is_still_intercepted() {
    let Some(directory) = private_root::trusted_root() else {
        return;
    };
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target = listener.local_addr().unwrap();
    let (config, root) = fixture_certificate("localhost");
    let upstream = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        TlsAcceptor::from(config).accept(socket).await.unwrap();
    });
    let (_child, address) = proxy(&directory, target, Some(&root));
    let socket = connect_tunnel(address, &format!("localhost.:{}", target.port())).await;
    // The client trusts only Airlock's CA, so the handshake succeeds only if
    // Airlock intercepted rather than passing the upstream's certificate on.
    let client = tls_client(&directory, socket, "localhost").await.unwrap();
    timeout(LIMIT, upstream).await.unwrap().unwrap();
    drop(client);
}

#[tokio::test]
async fn upstream_untrusted_wrong_name_and_expired_certificates_fail_before_downstream_handshake() {
    use rustls::AlertDescription::{BadCertificate, CertificateExpired, UnknownCA};
    use std::{
        io::{BufRead, BufReader},
        os::{fd::OwnedFd, unix::net::UnixStream},
    };
    for (case, host, expired, trusted, alert, cause) in [
        (
            "wrong name",
            "wrong.test",
            false,
            true,
            BadCertificate,
            "certificate not valid for name",
        ),
        (
            "expired",
            "localhost",
            true,
            true,
            CertificateExpired,
            "certificate expired",
        ),
        (
            "untrusted issuer",
            "localhost",
            false,
            false,
            UnknownCA,
            "UnknownIssuer",
        ),
    ] {
        for transport in TRANSPORTS {
            let Some(directory) = private_root::trusted_root() else {
                return;
            };
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let target = listener.local_addr().unwrap();
            let mut params = rcgen::CertificateParams::new(vec![host.to_owned()]).unwrap();
            // Distinguish the self-signed origin from the unrelated fallback root by issuer name.
            params
                .distinguished_name
                .push(rcgen::DnType::CommonName, host);
            if expired {
                let now = time::OffsetDateTime::now_utc();
                params.not_before = now - time::Duration::days(2);
                params.not_after = now - time::Duration::days(1);
            }
            let (config, root) = tls_config::certificate_from_params(params);
            let upstream = tokio::spawn(async move {
                let (socket, _) = listener.accept().await.unwrap();
                let error = TlsAcceptor::from(config).accept(socket).await.unwrap_err();
                assert!(
                    matches!(error.get_ref().and_then(|e| e.downcast_ref::<rustls::Error>()),
                Some(rustls::Error::AlertReceived(actual)) if *actual == alert),
                    "{transport:?} {case}: {error}"
                );
            });
            let (log, stderr) = UnixStream::pair().unwrap();
            log.set_read_timeout(Some(LIMIT)).unwrap();
            let (_child, address) = tls::proxy_with_stderr(
                &directory,
                target,
                trusted.then_some(root.as_str()),
                OwnedFd::from(stderr).into(),
            );
            let (socket, guards) =
                outer::connect(address, &format!("localhost:{}", target.port()), transport).await;
            let error = tls_client(&directory, socket, "localhost")
                .await
                .err()
                .expect("origin certificate failure");
            assert_eq!(
                error.kind(),
                std::io::ErrorKind::UnexpectedEof,
                "{transport:?} {case}: {error}"
            );
            timeout(LIMIT, upstream).await.unwrap().unwrap();
            let mut line = String::new();
            BufReader::new(log)
                .read_line(&mut line)
                .expect("missing relay diagnostic");
            assert!(
                line.contains("origin TLS handshake failed") && line.contains(cause),
                "{transport:?} {case}: {line}"
            );
            drop(guards);
        }
    }
}

#[tokio::test]
async fn inner_authority_scheme_nested_connect_and_upgrade_are_rejected_without_upstream_http() {
    let Some(directory) = private_root::trusted_root() else {
        return;
    };
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target = listener.local_addr().unwrap();
    let (config, root) = fixture_certificate("localhost");
    let upstream = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let mut socket = TlsAcceptor::from(config).accept(socket).await.unwrap();
        let mut bytes = Vec::new();
        let _ = socket.read_to_end(&mut bytes).await;
        assert!(bytes.is_empty(), "unexpected upstream plaintext: {bytes:?}");
    });
    let (_child, address) = proxy(&directory, target, Some(&root));
    let socket = connect_tunnel(address, &format!("localhost:{}", target.port())).await;
    let mut client = tls_client(&directory, socket, "localhost").await.unwrap();
    let host = format!("localhost:{}", target.port());
    let wrong_host = format!("wrong.test:{}", target.port());
    for (case, request) in [
        (
            "wrong Host name",
            format!("GET / HTTP/1.1\r\nHost: {wrong_host}\r\n\r\n"),
        ),
        (
            "omitted Host port",
            "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n".to_owned(),
        ),
        (
            "wrong URI name",
            format!("GET https://{wrong_host}/ HTTP/1.1\r\nHost: {host}\r\n\r\n"),
        ),
        (
            "plaintext scheme",
            format!("GET http://{host}/ HTTP/1.1\r\nHost: {host}\r\n\r\n"),
        ),
        (
            "nested CONNECT",
            format!("CONNECT {host} HTTP/1.1\r\nHost: {host}\r\n\r\n"),
        ),
        (
            "upgrade",
            format!(
                "GET / HTTP/1.1\r\nHost: {host}\r\nUpgrade: websocket\r\nConnection: upgrade\r\n\r\n"
            ),
        ),
    ] {
        client.write_all(request.as_bytes()).await.unwrap();
        let response = message(&mut client).await;
        let (head, body) = response.split_once("\r\n\r\n").unwrap();
        assert_eq!(
            head.lines().next(),
            Some("HTTP/1.1 400 Bad Request"),
            "{case}"
        );
        assert_eq!(
            body, "inner request must match CONNECT destination\n",
            "{case}"
        );
    }
    drop(client);

    timeout(LIMIT, upstream).await.unwrap().unwrap();
}

#[tokio::test]
async fn unselected_dns_port_and_ip_remain_opaque_on_http1() {
    let Some(directory) = private_root::trusted_root() else {
        return;
    };
    let selected = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let (_child, address) = proxy(&directory, selected.local_addr().unwrap(), None);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target = listener.local_addr().unwrap();
    let upstream = tokio::spawn(async move {
        for _ in 0..2 {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut bytes = [0; 12];
            socket.read_exact(&mut bytes).await.unwrap();
            assert_eq!(&bytes, b"opaque bytes");
            socket.write_all(b"echo").await.unwrap();
        }
    });
    for authority in [format!("localhost:{}", target.port()), target.to_string()] {
        let mut socket = connect_tunnel(address, &authority).await;
        socket.write_all(b"opaque bytes").await.unwrap();
        let mut reply = [0; 4];
        timeout(LIMIT, socket.read_exact(&mut reply))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&reply, b"echo");
        drop(socket);
    }
    upstream.await.unwrap();
    assert!(
        timeout(Duration::from_millis(50), selected.accept())
            .await
            .is_err()
    );
}

#[tokio::test]
async fn selected_tls_half_close_keeps_the_pending_response_alive() {
    let Some(directory) = private_root::trusted_root() else {
        return;
    };
    for transport in TRANSPORTS {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let target = listener.local_addr().unwrap();
        let (config, root) = fixture_certificate("localhost");
        let (received, request_seen) = oneshot::channel();
        let (reply, may_reply) = oneshot::channel();
        let upstream = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let mut socket = TlsAcceptor::from(config).accept(socket).await.unwrap();
            assert!(
                headers(&mut socket)
                    .await
                    .starts_with("GET /final HTTP/1.1"),
                "{transport:?}"
            );
            received.send(()).unwrap();
            may_reply.await.unwrap();
            socket
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nfinal")
                .await
                .unwrap();
            socket.shutdown().await.unwrap();
        });
        let (_child, address) = proxy(&directory, target, Some(&root));
        let (socket, mut guards) =
            outer::connect(address, &format!("localhost:{}", target.port()), transport).await;
        let mut client = tls_client(&directory, socket, "localhost").await.unwrap();
        client
            .write_all(
                format!(
                    "GET /final HTTP/1.1\r\nHost: localhost:{}\r\n\r\n",
                    target.port()
                )
                .as_bytes(),
            )
            .await
            .unwrap();
        timeout(LIMIT, request_seen)
            .await
            .unwrap_or_else(|_| panic!("{transport:?}: origin did not receive final request"))
            .unwrap();
        client.shutdown().await.unwrap();
        guards.wait_for_end_stream().await;
        reply.send(()).unwrap();
        let response = timeout(LIMIT, message(&mut client))
            .await
            .unwrap_or_else(|_| panic!("{transport:?}: no final response after half-close"));
        let (head, body) = response.split_once("\r\n\r\n").unwrap();
        assert_eq!(
            head.lines().next(),
            Some("HTTP/1.1 200 OK"),
            "{transport:?}"
        );
        assert_eq!(body, "final", "{transport:?}");
        upstream.await.unwrap();
        drop(client);
    }
}

#[tokio::test]
async fn pipelined_h1_rst_and_h2_reset_after_end_stream_cancel_owned_tls_upstream() {
    for origin_transport in TRANSPORTS {
        for transport in TRANSPORTS {
            let row = &format!("outer {transport:?}, origin {origin_transport:?}");
            let Some(directory) = private_root::trusted_root() else {
                return;
            };
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let target = listener.local_addr().unwrap();
            let (config, root) = match origin_transport {
                Transport::Http1 => fixture_certificate("localhost"),
                Transport::Http2 => h2_origin_config(),
            };
            let (received, request_seen) = oneshot::channel();
            let origin = async move {
                let (socket, _) = listener.accept().await.unwrap();
                let mut socket = TlsAcceptor::from(config).accept(socket).await.unwrap();
                match origin_transport {
                    Transport::Http1 => {
                        assert!(
                            headers(&mut socket)
                                .await
                                .starts_with("GET /pending HTTP/1.1"),
                            "{row}"
                        );
                        received.send(()).unwrap();
                        let result = socket.read(&mut [0]).await;
                        result.is_err() || matches!(result, Ok(0))
                    }
                    Transport::Http2 => {
                        let mut connection = h2::server::handshake(socket).await.unwrap();
                        let (request, _pending) = connection.accept().await.unwrap().unwrap();
                        assert_eq!(request.uri().path(), "/pending", "{row}");
                        received.send(()).unwrap();
                        connection.accept().await.is_none_or(|r| r.is_err())
                    }
                }
            };
            tokio::pin!(origin);
            let (_child, address) = proxy(&directory, target, Some(&root));
            let authority = format!("localhost:{}", target.port());
            let start = async {
                let (socket, guards) = outer::resettable(address, &authority, transport).await;
                let mut client = tls_client(&directory, socket, "localhost").await.unwrap();
                let request = format!(
                    "GET /pending HTTP/1.1\r\nHost: localhost:{}\r\n\r\n",
                    target.port()
                );
                client
                    .write_all(request.repeat(2).as_bytes())
                    .await
                    .unwrap();
                (client, guards)
            };
            let (mut client, mut guards) = tokio::select! {
                result = &mut origin => panic!("{row}: origin ended before reset: {result:?}"),
                started = timeout(LIMIT, start) => started.unwrap_or_else(|_| panic!("{row}: setup or pipelined write timed out")),
            };
            tokio::select! {
                result = &mut origin => panic!("{row}: origin ended before reset: {result:?}"),
                seen = timeout(LIMIT, request_seen) => seen.unwrap_or_else(|_| panic!("{row}: origin did not receive pending request")).unwrap(),
            };
            if transport == Transport::Http2 {
                client.shutdown().await.unwrap();
                guards.wait_for_end_stream().await;
                tokio::select! {
                    biased;
                    result = &mut origin => panic!("{row}: origin must still be pending after END_STREAM: {result:?}"),
                    _ = std::future::ready(()) => {},
                }
                guards
                    .reset
                    .as_ref()
                    .unwrap()
                    .lock()
                    .await
                    .send_reset(h2::Reason::CANCEL);
            } else {
                drop(client);
            }
            let result = timeout(LIMIT, origin)
                .await
                .unwrap_or_else(|_| panic!("{row}: reset did not close pending origin"));
            assert!(result, "{row}: expected origin closure after reset");
            drop(guards);
            let mut health = tokio::net::TcpStream::connect(address).await.unwrap();
            assert!(
                common::request(&mut health, "GET", "/health")
                    .await
                    .starts_with("HTTP/1.1 200"),
                "{row}"
            );
            drop(health);
        }
    }
}

#[tokio::test]
async fn reset_or_deadline_during_origin_tls_setup_closes_the_accepted_tunnel() {
    for transport in TRANSPORTS {
        stalled_setup(transport, SetupCase::ResetDuringTls).await;
    }
    // Exercise both timeout phases in one real deadline interval.
    tokio::join!(
        stalled_setup(Transport::Http2, SetupCase::TlsDeadline),
        stalled_setup(Transport::Http2, SetupCase::SettingsDeadline)
    );
}

#[derive(Debug, PartialEq, Eq)]
enum SetupCase {
    ResetDuringTls,
    TlsDeadline,
    SettingsDeadline,
}

/// Stall the origin at ClientHello or the H2 preface and observe closure after reset or timeout.
async fn stalled_setup(transport: Transport, case: SetupCase) {
    let Some(directory) = private_root::trusted_root() else {
        return;
    };
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target = listener.local_addr().unwrap();
    let (config, root) = h2_origin_config();
    let (_child, address) = proxy(&directory, target, Some(&root));
    let (socket, guards) =
        outer::resettable(address, &format!("localhost:{}", target.port()), transport).await;
    let connector = TlsConnector::from(instance_client_config(&directory));
    let exchange = connector.connect(ServerName::try_from("localhost").unwrap(), socket);
    let mut exchange = Box::pin(exchange);
    let client_hello = async {
        let (socket, _) = listener.accept().await.unwrap();
        tokio_rustls::LazyConfigAcceptor::new(rustls::server::Acceptor::default(), socket)
            .await
            .unwrap_or_else(|error| panic!("{transport:?}: invalid ClientHello: {error}"))
    };
    let hello = tokio::select! {
        _ = &mut exchange => panic!("{transport:?}: client handshake ended before origin ClientHello"),
        origin = timeout(LIMIT, client_hello) => origin.unwrap_or_else(|_| panic!("{transport:?}: no origin ClientHello")),
    };
    let mut origin: outer::BoxIo = if case == SetupCase::SettingsDeadline {
        let mut tls = hello.into_stream(config).await.unwrap();
        let mut preface = [0; 24];
        timeout(LIMIT, tls.read_exact(&mut preface))
            .await
            .expect("Http2: no origin preface")
            .unwrap();
        assert_eq!(&preface, b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n");
        Box::new(tls)
    } else {
        Box::new(hello.io)
    };
    if case != SetupCase::ResetDuringTls {
        // The CLI’s crate-private CONNECT_TIMEOUT is not visible to integration tests.
        const SETUP_DEADLINE: Duration = Duration::from_secs(10);
        let milestone = std::time::Instant::now();
        assert!(
            timeout(SETUP_DEADLINE + LIMIT, exchange)
                .await
                .expect("Http2: setup deadline did not close the tunnel")
                .is_err()
        );
        let elapsed = milestone.elapsed();
        assert!(
            // The production timer starts before the test sees its milestone, so leave
            // room for slow setup; a halved deadline still fails.
            elapsed >= SETUP_DEADLINE / 2,
            "{case:?}: tunnel closed early after {elapsed:?}"
        );
    } else if let Some(send) = &guards.reset {
        send.lock().await.send_reset(h2::Reason::CANCEL);
    } else {
        drop(exchange);
    }
    if case == SetupCase::SettingsDeadline {
        // The client SETTINGS can follow its preface before the connection closes.
        let _ = timeout(LIMIT, origin.read_to_end(&mut Vec::new()))
            .await
            .expect("Http2: SETTINGS deadline did not close origin");
    } else {
        let closed = timeout(LIMIT, origin.read(&mut [0]))
            .await
            .unwrap_or_else(|_| panic!("{transport:?}: reset or deadline did not close origin"));
        assert!(
            matches!(closed, Ok(0))
                || closed.is_err_and(|e| e.kind() == std::io::ErrorKind::ConnectionReset),
            "{transport:?}: expected origin closure"
        );
    }
}

fn h2_origin_config() -> (Arc<rustls::ServerConfig>, String) {
    let (mut config, root) = fixture_certificate("localhost");
    Arc::get_mut(&mut config).unwrap().alpn_protocols = vec![b"h2".to_vec(), b"http/1.1".to_vec()];
    (config, root)
}

#[tokio::test]
async fn h1_upload_and_response_stream_with_trailers_on_one_h2_origin() {
    use hyper::{HeaderMap, Response, body::Bytes};
    let Some(directory) = private_root::trusted_root() else {
        return;
    };
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target = listener.local_addr().unwrap();
    let authority = format!("localhost:{}", target.port());
    let expected = format!("https://{authority}/upload?q=1");
    let (config, root) = h2_origin_config();
    let (partial, seen) = oneshot::channel();
    let (resume, resumed) = oneshot::channel();
    let upstream = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let tls = TlsAcceptor::from(config).accept(socket).await.unwrap();
        assert_eq!(tls.get_ref().1.alpn_protocol(), Some(b"h2".as_slice()));
        let mut origin = h2::server::handshake(tls).await.unwrap();
        let (request, mut response) = origin.accept().await.unwrap().unwrap();
        assert_eq!(request.uri().to_string(), expected);
        assert_eq!(request.headers()["te"], "trailers");
        for absent in ["connection", "host", "transfer-encoding", "x-hop"] {
            assert!(!request.headers().contains_key(absent));
        }
        let exchange = async {
            let mut body = request.into_body();
            assert_eq!(body.data().await.unwrap().unwrap(), "one");
            partial.send(()).unwrap();
            assert_eq!(body.data().await.unwrap().unwrap(), "two");
            assert!(body.data().await.is_none());
            let trailers = body.trailers().await.unwrap().unwrap();
            assert_eq!(trailers["x-end"], "upload");
            assert!(!trailers.contains_key("x-hop"));
            let head = Response::builder()
                .header("trailer", "x-end")
                .header("content-length", 6)
                .body(())
                .unwrap();
            let mut body = response.send_response(head, false).unwrap();
            body.send_data(Bytes::from_static(b"one"), false).unwrap();
            resumed.await.unwrap();
            body.send_data(Bytes::from_static(b"two"), false).unwrap();
            let mut trailers = HeaderMap::new();
            trailers.insert("x-end", "download".parse().unwrap());
            body.send_trailers(trailers).unwrap();
        };
        tokio::select! { _ = exchange => {}, other = origin.accept() => panic!("premature second request: {other:?}") }
        let (next, mut respond) = origin.accept().await.unwrap().unwrap();
        assert_eq!(next.method(), hyper::Method::OPTIONS);
        assert_eq!(next.uri().path(), "*");
        respond.send_response(Response::new(()), true).unwrap();
        // The test client closes the tunnel after reading the second response.
        assert!(origin.accept().await.is_none_or(|r| r.is_err()));
    });
    let (_child, address) = proxy(&directory, target, Some(&root));
    let mut client = tls_client(
        &directory,
        connect_tunnel(address, &authority).await,
        "localhost",
    )
    .await
    .unwrap();
    client.write_all(format!("POST /upload?q=1 HTTP/1.1\r\nHost: {authority}\r\nTransfer-Encoding: chunked\r\nTE: trailers\r\nConnection: te, x-hop\r\nTrailer: x-end, x-hop\r\n\r\n3\r\none\r\n").as_bytes()).await.unwrap();
    timeout(LIMIT, seen).await.unwrap().unwrap();
    client
        .write_all(b"3\r\ntwo\r\n0\r\nx-end: upload\r\nx-hop: remove\r\n\r\n")
        .await
        .unwrap();
    let head = headers(&mut client).await;
    assert!(
        head.starts_with("HTTP/1.1 200") && head.contains("transfer-encoding: chunked"),
        "{head}"
    );
    let mut first = [0; 8];
    timeout(LIMIT, client.read_exact(&mut first))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&first, b"3\r\none\r\n");
    resume.send(()).unwrap();
    let end = b"3\r\ntwo\r\n0\r\nx-end: download\r\n\r\n";
    let mut bytes = vec![0; end.len()];
    timeout(LIMIT, client.read_exact(&mut bytes))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&bytes, end);
    client
        .write_all(format!("OPTIONS * HTTP/1.1\r\nHost: {authority}\r\n\r\n").as_bytes())
        .await
        .unwrap();
    assert!(headers(&mut client).await.starts_with("HTTP/1.1 200"));
    drop(client);
    timeout(LIMIT, upstream).await.unwrap().unwrap();
}
