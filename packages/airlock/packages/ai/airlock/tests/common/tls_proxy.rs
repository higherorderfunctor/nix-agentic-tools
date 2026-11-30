// cspell:words alpn rcgen rustls
use airlock::ca::{self, RuntimeBase};
use rcgen::{CertificateParams, KeyPair};
use rustls::{
    ClientConfig, ServerConfig,
    pki_types::{PrivatePkcs8KeyDer, ServerName},
};
use std::{fs, io, net::SocketAddr, process::Stdio, sync::Arc, time::Duration};
use tempfile::TempDir;
use tokio::{net::TcpStream, time::timeout};
use tokio_rustls::TlsConnector;
pub fn fixture_certificate(host: &str) -> (Arc<ServerConfig>, String) {
    certificate_from_params(CertificateParams::new(vec![host.to_owned()]).unwrap())
}

pub fn certificate_from_params(parameters: CertificateParams) -> (Arc<ServerConfig>, String) {
    let key = KeyPair::generate().unwrap();
    let certificate = parameters.self_signed(&key).unwrap();
    let mut config =
        ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(
                vec![certificate.der().clone()],
                PrivatePkcs8KeyDer::from(key.serialize_der()).into(),
            )
            .unwrap();
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    (Arc::new(config), certificate.pem())
}

pub const LIMIT: Duration = Duration::from_secs(3);
pub async fn outer(address: SocketAddr, target: &str) -> TcpStream {
    let mut socket = TcpStream::connect(address).await.unwrap();
    assert!(
        super::common::request(&mut socket, "CONNECT", target)
            .await
            .starts_with("HTTP/1.1 200")
    );
    socket
}
pub fn proxy(
    directory: &TempDir,
    target: SocketAddr,
    root: Option<&str>,
) -> (super::cli_server::Process, SocketAddr) {
    proxy_with_stderr(directory, target, root, Stdio::inherit())
}

pub fn proxy_with_stderr(
    directory: &TempDir,
    target: SocketAddr,
    root: Option<&str>,
    stderr: Stdio,
) -> (super::cli_server::Process, SocketAddr) {
    let base = RuntimeBase::home(directory.path().to_owned()).unwrap();
    ca::init(&base, &"default".parse().unwrap()).unwrap();
    let fallback = fixture_certificate("unused.test").1;
    let path = directory.path().join("upstream.pem");
    fs::write(&path, root.unwrap_or(&fallback)).unwrap();
    let config = serde_json::json!({"listen":{"host":"127.0.0.1","port":0}, "interception":{"base":directory.path(), "instance":"default", "destinations":[format!("localhost:{}",target.port())],"upstream_roots":path}});
    let path = directory.path().join("config.json");
    fs::write(&path, config.to_string()).unwrap();
    super::cli_server::start(
        super::process::command()
            .args(["serve", "--config"])
            .arg(path)
            .stderr(stderr),
    )
}

pub fn client_config(directory: &TempDir) -> Arc<ClientConfig> {
    let pem =
        pem::parse(fs::read(directory.path().join("runtime/default/ca.pem")).unwrap()).unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(pem.into_contents().into()).unwrap();
    let mut config = rustls::ClientConfig::builder()
        .with_root_certificates(roots)
        .with_no_client_auth();
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    Arc::new(config)
}

pub async fn tls_client(
    directory: &TempDir,
    socket: TcpStream,
    name: &str,
) -> io::Result<tokio_rustls::client::TlsStream<TcpStream>> {
    timeout(
        LIMIT,
        TlsConnector::from(client_config(directory))
            .connect(ServerName::try_from(name.to_owned()).unwrap(), socket),
    )
    .await
    .unwrap()
}
