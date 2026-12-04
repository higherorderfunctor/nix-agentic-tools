// cspell:words alpn
//! Exercise the relay directly, without either CONNECT driver.
use super::*;
use crate::config::{Config, ConfigError, Selection, SelectionError};
use crate::tls_config::{client_config, fixture_certificate};
use http_body_util::{BodyExt, Empty, Full};
use hyper::{Response, StatusCode, body::Bytes, service::service_fn};
use hyper_util::rt::TokioIo;
use tokio::{
    io::{DuplexStream, duplex},
    net::TcpListener,
    task::JoinHandle,
};
use tokio_rustls::TlsAcceptor;

struct Exchange {
    client: DuplexStream,
    connector: TlsConnector,
    listener: TcpListener,
    origin: TlsAcceptor,
    relay: JoinHandle<Result<(), ExchangeError>>,
}

impl Exchange {
    async fn new(origin_name: &str, selected_port: Option<u16>) -> Option<Self> {
        let directory = crate::private_root::trusted_root()?;
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let (origin, root) = fixture_certificate(origin_name);
        let extra = directory.path().join("origin.pem");
        fs::write(&extra, root).unwrap();
        let base = RuntimeBase::home(directory.path().into()).unwrap();
        let instance = "selected".parse().unwrap();
        let connector = TlsConnector::from(client_config(&init(&base, &instance).unwrap()));
        let policy =
            configured_policy(directory.path(), selected_port.unwrap_or(port), &extra).unwrap();
        let (client, server) = duplex(8192);
        let target = ConnectTarget::parse(&format!("localhost:{port}").parse().unwrap()).unwrap();
        let relay =
            tokio::spawn(async move { policy.interceptor().unwrap().relay(server, target).await });
        Some(Self {
            client,
            connector,
            listener,
            origin: TlsAcceptor::from(origin),
            relay,
        })
    }
}

#[tokio::test]
async fn invalid_origin_never_completes_client_tls() {
    let Some(exchange) = Exchange::new("wrong.test", None).await else {
        return;
    };
    timeout(CONNECT_TIMEOUT, async {
        let origin = async {
            let (socket, _) = exchange.listener.accept().await.unwrap();
            exchange.origin.accept(socket).await
        };
        let client = exchange
            .connector
            .connect(ServerName::try_from("localhost").unwrap(), exchange.client);
        let (_, downstream) = tokio::join!(origin, client);
        assert!(
            downstream.is_err(),
            "client accepted a leaf before origin authentication"
        );
        let Err(ExchangeError::OriginTls(error)) = exchange.relay.await.unwrap() else {
            panic!("expected an origin TLS handshake error");
        };
        let tls_error = error
            .get_ref()
            .and_then(|cause| cause.downcast_ref::<rustls::Error>());
        assert!(matches!(
            tls_error,
            Some(rustls::Error::InvalidCertificate(
                rustls::CertificateError::NotValidForNameContext { .. }
            ))
        ));
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn selected_leaf_serves_only_requests_bound_to_authenticated_origin() {
    let Some(exchange) = Exchange::new("localhost", None).await else {
        return;
    };
    let target = format!(
        "localhost:{}",
        exchange.listener.local_addr().unwrap().port()
    );
    timeout(CONNECT_TIMEOUT, async {
        let origin = async {
            let (socket, _) = exchange.listener.accept().await.unwrap();
            let stream = exchange.origin.accept(socket).await.unwrap();
            let target = target.as_str();
            hyper::server::conn::http1::Builder::new()
                .serve_connection(
                    TokioIo::new(stream),
                    service_fn(|req| async move {
                        assert_eq!(req.headers()[HOST], target);
                        assert!(matches!(
                            (
                                req.method().as_str(),
                                req.uri().path_and_query().unwrap().as_str()
                            ),
                            ("GET", "/forward?q=1") | ("OPTIONS", "*")
                        ));
                        Ok::<_, std::convert::Infallible>(Response::new(Full::new(
                            Bytes::from_static(b"origin response"),
                        )))
                    }),
                )
                .await
                .unwrap();
        };
        let client = async {
            // Trust only the instance CA and require a leaf valid for the selected name.
            let stream = exchange
                .connector
                .connect(ServerName::try_from("localhost").unwrap(), exchange.client)
                .await
                .unwrap();
            let (mut sender, driver) = hyper::client::conn::http1::handshake(TokioIo::new(stream))
                .await
                .unwrap();
            let driver = tokio::spawn(driver.without_shutdown());
            for (method, host, uri, status) in [
                ("GET", "other.test", "/refused", StatusCode::BAD_REQUEST),
                ("GET", target.as_str(), "*", StatusCode::BAD_REQUEST),
                ("OPTIONS", "other.test", "*", StatusCode::BAD_REQUEST),
                ("OPTIONS", target.as_str(), "*", StatusCode::OK),
                ("GET", target.as_str(), "/forward?q=1", StatusCode::OK),
            ] {
                let mut request = Request::builder()
                    .method(method)
                    .uri(uri)
                    .header(HOST, host);
                if uri == "/forward?q=1" {
                    request = request.header(hyper::header::CONNECTION, "close, Host");
                }
                let request = request.body(Empty::<Bytes>::new()).unwrap();
                let response = sender.send_request(request).await.unwrap();
                assert_eq!(response.status(), status);
                let body = response.into_body().collect().await.unwrap().to_bytes();
                if status == StatusCode::OK {
                    assert_eq!(body, "origin response");
                }
            }
            drop(sender);
            driver.await.unwrap().unwrap();
        };
        tokio::join!(origin, client);
        exchange.relay.await.unwrap().unwrap();
    })
    .await
    .unwrap();
}

fn configured_policy(base: &Path, port: u16, bundle: &Path) -> Result<Selection, ConfigError> {
    let config: Config = serde_json::from_value(serde_json::json!({
        "interception": {
            "base": base,
            "destinations": [format!("localhost:{port}")],
            "instance": "selected",
            "upstream_roots": bundle,
        },
        "listen": {"host": "127.0.0.1", "port": 0},
    }))
    .unwrap();
    config.interception_policy(&base.join("config.json"))
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn redirected_tls_checks_name_port_and_address_before_dialing() {
    let Some(directory) = crate::private_root::trusted_root() else {
        return;
    };
    let base = RuntimeBase::home(directory.path().into()).unwrap();
    let instance = "selected".parse().unwrap();
    let connector = TlsConnector::from(client_config(&init(&base, &instance).unwrap()));
    let bundle = directory.path().join("roots.pem");
    fs::write(&bundle, fixture_certificate("localhost").1).unwrap();
    let listener = TcpListener::bind("0.0.0.0:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let selection = configured_policy(directory.path(), port, &bundle).unwrap();
    let interceptor = selection.interceptor().unwrap();

    for (name, address, expected) in [
        ("other.test", ([127, 0, 0, 1], port), "unselected"),
        (
            "localhost",
            ([127, 0, 0, 1], if port == 1 { 2 } else { 1 }),
            "unselected",
        ),
        ("localhost", ([127, 0, 0, 2], port), "address"),
    ] {
        let (client, server) = duplex(8192);
        let handshake = connector.connect(ServerName::try_from(name).unwrap(), client);
        let relay = interceptor.relay_redirected(server, address.into());
        let (handshake, relay) = timeout(CONNECT_TIMEOUT, async { tokio::join!(handshake, relay) })
            .await
            .unwrap();
        assert!(handshake.is_err());
        match (expected, relay) {
            ("unselected", Err(ExchangeError::Unselected)) => {}
            (
                "address",
                Err(ExchangeError::Connect(crate::upstream::UpstreamError::Destination)),
            ) => {}
            (_, outcome) => panic!("unexpected result for {name} at {address:?}: {outcome:?}"),
        }
    }
    assert!(
        timeout(std::time::Duration::from_millis(50), listener.accept())
            .await
            .is_err()
    );
}

/// A configured root bundle builds a policy only when every block is a complete certificate.
#[test]
fn configured_root_bundle_accepts_only_complete_certificates() {
    let Some(directory) = crate::private_root::trusted_root() else {
        return;
    };
    let base = RuntimeBase::home(directory.path().into()).unwrap();
    init(&base, &"selected".parse().unwrap()).unwrap();
    let bundle = directory.path().join("roots.pem");
    let policy = |contents: &str| {
        fs::write(&bundle, contents).unwrap();
        configured_policy(directory.path(), 443, &bundle)
    };
    let valid = fixture_certificate("localhost").1;
    policy(&format!(
        "-----BEGINNING OF TRUST BUNDLE-----\r{}",
        valid.lines().collect::<Vec<_>>().join("\r")
    ))
    .expect("CR-only certificate with preamble");
    for (case, contents) in [
        ("no certificate", "not a certificate".to_owned()),
        (
            "unknown section",
            format!("{valid}-----BEGIN CMS-----\nAA==\n-----END CMS-----\n"),
        ),
        (
            "private key",
            format!("{valid}{}", KeyPair::generate().unwrap().serialize_pem()),
        ),
        (
            "certificate behind a non-boundary line",
            format!("{valid}not a PEM boundary: {valid}"),
        ),
    ] {
        assert!(
            matches!(
                policy(&contents),
                Err(ConfigError::Interception {
                    source: SelectionError::Interception(InterceptError::Roots),
                    ..
                })
            ),
            "{case}"
        );
    }
    for (case, contents) in [
        ("truncated only certificate", String::new()),
        ("truncated trailing certificate", valid.clone()),
    ] {
        assert!(
            matches!(
                policy(&format!("{contents}-----BEGIN CERTIFICATE-----\nAA==\n")),
                Err(ConfigError::Interception {
                    source: SelectionError::Interception(InterceptError::CertificatePem(
                        rustls::pki_types::pem::Error::MissingSectionEnd { .. },
                    )),
                    ..
                })
            ),
            "{case}"
        );
    }
}

#[test]
fn upstream_trust_requires_at_least_one_usable_root() {
    let directory = tempfile::tempdir().unwrap();
    let missing = directory.path().join("missing.pem");
    let native = || rustls_native_certs::load_certs_from_paths(Some(&missing), None);
    assert!(
        matches!(upstream_roots(native(), None), Err(InterceptError::NativeRoots(errors)) if !errors.is_empty()),
        "native loader error without bundle"
    );
    let bundle = directory.path().join("root.pem");
    fs::write(&bundle, fixture_certificate("localhost").1).unwrap();
    let mut malformed = rustls_native_certs::CertificateResult::default();
    malformed.certs.push(vec![0].into());
    for (case, native) in [
        ("native loader error + bundle", native()),
        ("bad native DER + bundle", malformed),
    ] {
        let roots =
            upstream_roots(native, Some(&bundle)).unwrap_or_else(|error| panic!("{case}: {error}"));
        assert_eq!(roots.len(), 1, "{case}");
    }
    assert!(
        matches!(
            upstream_roots(Default::default(), None),
            Err(InterceptError::Roots)
        ),
        "empty load without bundle"
    );
}

#[tokio::test]
async fn relay_refuses_unselected_port_before_dial() {
    let Some(exchange) = Exchange::new("localhost", Some(1)).await else {
        return;
    };
    let client = exchange
        .connector
        .connect(ServerName::try_from("localhost").unwrap(), exchange.client);
    tokio::select! {
        biased;
        _ = exchange.listener.accept() => panic!("dialed unselected port"),
        result = async {tokio::join!(exchange.relay, client).0} => assert!(matches!(result.unwrap(), Err(ExchangeError::Unselected))),
    }
}
