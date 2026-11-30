//! Exercise the relay directly, without either CONNECT driver.
use super::*;
use crate::tls_fixture::{client_config, fixture_certificate};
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
    async fn new(origin_name: &str) -> Option<Self> {
        let directory = crate::private_root::trusted_root()?;
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let (origin, root) = fixture_certificate(origin_name);
        let extra = directory.path().join("origin.pem");
        fs::write(&extra, root).unwrap();
        let base = RuntimeBase::home(directory.path().into()).unwrap();
        let instance = "selected".parse().unwrap();
        let connector = TlsConnector::from(client_config(&init(&base, &instance).unwrap()));
        let policy = Interceptor::new(
            Authority::open(&base, &instance).unwrap(),
            [("localhost".to_owned(), [port].into())].into(),
            Some(&extra),
        )
        .unwrap();
        let (client, server) = duplex(8192);
        let target = ConnectTarget::parse(&format!("localhost:{port}").parse().unwrap()).unwrap();
        let relay = tokio::spawn(async move { policy.relay(server, target).await });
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
    let Some(exchange) = Exchange::new("wrong.test").await else {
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
        let (upstream, downstream) = tokio::join!(origin, client);
        assert!(upstream.is_err());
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
    let Some(exchange) = Exchange::new("localhost").await else {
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
            hyper::server::conn::http1::Builder::new()
                .serve_connection(
                    TokioIo::new(stream),
                    service_fn(|req| async move {
                        assert!(matches!(
                            (req.method().as_str(), req.uri().path()),
                            ("GET", "/forward") | ("OPTIONS", "*")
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
                    request = request.header(hyper::header::CONNECTION, "close");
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
