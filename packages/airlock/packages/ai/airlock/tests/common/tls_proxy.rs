// cspell:words alpn rcgen rustls
use crate::tls_config::{client_config, fixture_certificate};
use airlock::ca::{self, RuntimeBase};
use rustls::pki_types::ServerName;
use std::{
    fs, io,
    net::SocketAddr,
    process::{Command, Stdio},
    time::Duration,
};
use tempfile::TempDir;
use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::TcpStream,
    time::timeout,
};
use tokio_rustls::TlsConnector;
pub const LIMIT: Duration = Duration::from_secs(3);
/// Send CONNECT and return the socket after the proxy accepts it.
pub async fn connect_tunnel(address: SocketAddr, target: &str) -> TcpStream {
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
    let root = root
        .map(std::borrow::Cow::Borrowed)
        .unwrap_or_else(|| std::borrow::Cow::Owned(fixture_certificate("unused.test").1));
    selected_proxy(
        directory,
        &[format!("localhost:{}", target.port())],
        &root,
        super::process::command().stderr(stderr),
    )
}

/// Start an intercepting proxy with the selected authorities, PEM trust roots and process settings supplied by the test.
pub fn selected_proxy(
    directory: &TempDir,
    authorities: &[String],
    root: &str,
    command: &mut Command,
) -> (super::cli_server::Process, SocketAddr) {
    let base = RuntimeBase::home(directory.path().to_owned()).unwrap();
    ca::init(&base, &"default".parse().unwrap()).unwrap();
    let path = directory.path().join("upstream.pem");
    fs::write(&path, root.as_bytes()).unwrap();
    let config = serde_json::json!({"listen":{"host":"127.0.0.1","port":0}, "interception":{"base":directory.path(), "instance":"default", "destinations":authorities,"upstream_roots":path}});
    let path = directory.path().join("config.json");
    fs::write(&path, config.to_string()).unwrap();
    super::cli_server::start(command.args(["serve", "--config"]).arg(path))
}

/// A client config that trusts only the `default` instance CA under `directory`.
pub fn instance_client_config(directory: &TempDir) -> std::sync::Arc<rustls::ClientConfig> {
    client_config(&directory.path().join("runtime/default/ca.pem"))
}

pub async fn tls_client<T: AsyncRead + AsyncWrite + Unpin>(
    directory: &TempDir,
    socket: T,
    name: &str,
) -> io::Result<tokio_rustls::client::TlsStream<T>> {
    timeout(
        LIMIT,
        TlsConnector::from(instance_client_config(directory))
            .connect(ServerName::try_from(name.to_owned()).unwrap(), socket),
    )
    .await
    .unwrap()
}
