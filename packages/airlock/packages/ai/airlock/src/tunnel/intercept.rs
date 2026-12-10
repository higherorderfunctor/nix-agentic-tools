//! Verify the selected origin before presenting a locally signed certificate.
// cspell:words alpn rcgen rustls thiserror Zeroizing
pub(crate) mod http;

use crate::{
    ca::{Authority, CLOCK_SKEW},
    http::authority::ConnectTarget,
    upstream::{CONNECT_TIMEOUT, connect_upstream},
};
use rcgen::{CertificateParams, ExtendedKeyUsagePurpose, Issuer, KeyPair, KeyUsagePurpose};
use rustls::{
    ClientConfig, RootCertStore, ServerConfig,
    client::Resumption,
    pki_types::{CertificateDer, PrivatePkcs8KeyDer, ServerName, pem::PemObject},
    server::Acceptor,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs, io,
    path::Path,
    sync::{Arc, Mutex},
};
use thiserror::Error;
use time::{Duration, OffsetDateTime};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    time::timeout,
};
use tokio_rustls::{LazyConfigAcceptor, TlsConnector};
use zeroize::Zeroizing;

#[derive(Debug, Error)]
pub enum InterceptError {
    #[error("invalid upstream root bundle")]
    Roots,
    #[error("could not load system trust roots: {0:?}")]
    NativeRoots(Vec<rustls_native_certs::Error>),
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Pem(#[from] pem::PemError),
    #[error(transparent)]
    CertificatePem(#[from] rustls::pki_types::pem::Error),
    #[error(transparent)]
    Tls(#[from] rustls::Error),
}

#[derive(Debug, Error)]
pub(crate) enum ExchangeError {
    #[error(transparent)]
    Connect(#[from] crate::upstream::UpstreamError),
    #[error("destination is not selected for interception")]
    Unselected,
    #[error("client SNI does not match the selected destination")]
    Name,
    #[error("origin TLS handshake failed: {0}")]
    OriginTls(#[source] io::Error),
    #[error("instance CA is not currently valid")]
    Expired,
    #[error("leaf cache lock poisoned")]
    Cache,
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Tls(#[from] rustls::Error),
    #[error(transparent)]
    Sign(#[from] rcgen::Error),
    #[error(transparent)]
    Timeout(#[from] tokio::time::error::Elapsed),
    #[error(transparent)]
    Http(#[from] hyper::Error),
}

/// A slot per configured DNS name, shared across that name’s selected ports.
struct Destination {
    ports: BTreeSet<u16>,
    leaf: Mutex<Option<Leaf>>,
}
struct Leaf {
    not_before: OffsetDateTime,
    not_after: OffsetDateTime,
    config: Arc<ServerConfig>,
}
pub(crate) struct Interceptor {
    authority: Authority,
    destinations: BTreeMap<String, Destination>,
    upstream: TlsConnector,
}

enum RelayTarget {
    Connect(ConnectTarget),
    #[cfg(target_os = "linux")]
    Redirected(std::net::SocketAddr),
}

const HTTP1: &[u8] = b"http/1.1";
const HTTP2: &[u8] = b"h2";

/// Combine usable native roots with every certificate in the explicitly configured bundle.
fn upstream_roots(
    native: rustls_native_certs::CertificateResult,
    extra: Option<&Path>,
) -> Result<RootCertStore, InterceptError> {
    let mut roots = RootCertStore::empty();
    roots.add_parsable_certificates(native.certs);
    if let Some(path) = extra {
        let bundle = fs::read(path)?;
        // Only pki-types reports incomplete sections; only pem exposes unknown labels.
        let certificates =
            CertificateDer::pem_slice_iter(&bundle).collect::<Result<Vec<_>, _>>()?;
        let blocks = pem::parse_many(&bundle)?;
        if blocks.is_empty()
            || blocks.len() != certificates.len()
            || blocks.iter().any(|block| block.tag() != "CERTIFICATE")
        {
            return Err(InterceptError::Roots);
        }
        for certificate in certificates {
            roots.add(certificate)?;
        }
    }
    if roots.is_empty() {
        if !native.errors.is_empty() {
            return Err(InterceptError::NativeRoots(native.errors));
        }
        return Err(InterceptError::Roots);
    }
    Ok(roots)
}

impl Interceptor {
    /// Load the origin trust roots and allocate one leaf slot per selected name.
    pub(crate) fn new(
        authority: Authority,
        destinations: BTreeMap<String, BTreeSet<u16>>,
        extra: Option<&Path>,
    ) -> Result<Self, InterceptError> {
        let roots = upstream_roots(rustls_native_certs::load_native_certs(), extra)?;
        let mut upstream = ClientConfig::builder()
            .with_root_certificates(roots)
            .with_no_client_auth();
        upstream.alpn_protocols = vec![HTTP2.to_vec(), HTTP1.to_vec()];
        // Check the origin's current certificate on every CONNECT.
        upstream.resumption = Resumption::disabled();
        Ok(Self {
            authority,
            destinations: destinations
                .into_iter()
                .map(|(host, ports)| {
                    (
                        host,
                        Destination {
                            ports,
                            leaf: Mutex::new(None),
                        },
                    )
                })
                .collect(),
            upstream: TlsConnector::from(Arc::new(upstream)),
        })
    }
    pub(crate) fn contains(&self, target: &ConnectTarget) -> bool {
        target
            .dns_destination()
            .is_some_and(|(name, port)| self.selects(name, port))
    }

    fn selects(&self, name: &str, port: u16) -> bool {
        self.destinations
            .get(name)
            .is_some_and(|destination| destination.ports.contains(&port))
    }

    /// A CONNECT tunnel supplies the expected origin name before the client hello.
    pub(crate) async fn relay(
        &self,
        client: impl AsyncRead + AsyncWrite + Unpin + Send + 'static,
        target: ConnectTarget,
    ) -> Result<(), ExchangeError> {
        if !self.contains(&target) {
            return Err(ExchangeError::Unselected);
        }
        self.exchange(client, RelayTarget::Connect(target)).await
    }

    /// A redirected flow supplies its TCP destination. TLS supplies the name.
    #[cfg(target_os = "linux")]
    pub(crate) async fn relay_redirected(
        &self,
        client: impl AsyncRead + AsyncWrite + Unpin + Send + 'static,
        destination: std::net::SocketAddr,
    ) -> Result<(), ExchangeError> {
        self.exchange(client, RelayTarget::Redirected(destination))
            .await
    }

    /// Authenticate origin TLS before completing client TLS and serving inner HTTP.
    async fn exchange(
        &self,
        client: impl AsyncRead + AsyncWrite + Unpin + Send + 'static,
        target: RelayTarget,
    ) -> Result<(), ExchangeError> {
        let tasks = http::OriginTasks::default();
        let (client, origin, host, port) = timeout(CONNECT_TIMEOUT, async {
            let hello = LazyConfigAcceptor::new(Acceptor::default(), client).await?;
            let name = hello
                .client_hello()
                .server_name()
                .ok_or(ExchangeError::Name)?
                .to_ascii_lowercase();
            let server_name =
                ServerName::try_from(name.clone()).map_err(|_| ExchangeError::Name)?;
            let (port, socket) = match target {
                RelayTarget::Connect(target) => {
                    let (host, port) = target.dns_destination().ok_or(ExchangeError::Unselected)?;
                    if name != host {
                        return Err(ExchangeError::Name);
                    }
                    (port, connect_upstream(target).await?)
                }
                #[cfg(target_os = "linux")]
                RelayTarget::Redirected(destination) => {
                    let port = destination.port();
                    if !self.selects(&name, port) {
                        return Err(ExchangeError::Unselected);
                    }
                    let socket = crate::upstream::connect_redirected(&name, destination).await?;
                    (port, socket)
                }
            };
            let origin = self
                .upstream
                .connect(server_name, socket)
                .await
                .map_err(ExchangeError::OriginTls)?;
            let h2 = origin.get_ref().1.alpn_protocol() == Some(HTTP2);
            let origin = tasks.connect(origin, h2).await?;
            let client = hello
                .into_stream(self.leaf_at(&name, OffsetDateTime::now_utc())?)
                .await?;
            Ok::<_, ExchangeError>((client, origin, name, port))
        })
        .await??;
        http::serve(client, origin, host, port).await?;
        Ok(())
    }
    // Renew a day before expiry, unless the CA itself expires with the leaf.
    fn leaf_at(&self, host: &str, now: OffsetDateTime) -> Result<Arc<ServerConfig>, ExchangeError> {
        let validity = self.authority.validity;
        if !validity.contains(now) {
            return Err(ExchangeError::Expired);
        }
        let crate::ca::Validity { start, end } = validity;
        let mut slot = self
            .destinations
            .get(host)
            .ok_or(ExchangeError::Name)?
            .leaf
            .lock()
            .map_err(|_| ExchangeError::Cache)?;
        if let Some(leaf) = slot.as_ref()
            && now >= leaf.not_before
            && (leaf.not_after == end || now < leaf.not_after - Duration::days(1))
        {
            return Ok(leaf.config.clone());
        }
        let key = Zeroizing::new(KeyPair::generate()?);
        let mut params = CertificateParams::new(vec![host.to_owned()])?;
        params.not_before = (now - CLOCK_SKEW).max(start);
        params.not_after = (now + Duration::days(7)).min(end);
        params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
        params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
        let issuer = Issuer::from_ca_cert_der(
            &self.authority.certificate_der().into(),
            self.authority.signing_key(),
        )?;
        let cert = params.signed_by(&*key, &issuer)?;
        let mut config = ServerConfig::builder()
            .with_no_client_auth()
            .with_single_cert(
                vec![cert.der().clone()],
                PrivatePkcs8KeyDer::from(key.serialize_der()).into(),
            )?;
        config.alpn_protocols = vec![HTTP1.to_vec()];
        let config = Arc::new(config);
        *slot = Some(Leaf {
            not_before: params.not_before,
            not_after: params.not_after,
            config: config.clone(),
        });
        Ok(config)
    }
}

#[cfg(test)]
mod tests;
