//! TLS fixtures for the direct relay and CONNECT integration tests.
// cspell:words alpn rcgen rustls
use rcgen::{CertificateParams, KeyPair};
use rustls::{ServerConfig, pki_types::PrivatePkcs8KeyDer};
use std::sync::Arc;

/// A self-signed HTTP/1.1 server config for `host`, plus its certificate PEM for a client to trust.
pub fn fixture_certificate(host: &str) -> (Arc<ServerConfig>, String) {
    certificate_from_params(CertificateParams::new(vec![host.to_owned()]).unwrap())
}

/// Like `fixture_certificate`, but from custom parameters (e.g. expired or wrong-name certificates).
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

/// An HTTP/1.1 client config that trusts only the PEM certificate at `certificate`, never system roots.
pub fn client_config(certificate: &std::path::Path) -> Arc<rustls::ClientConfig> {
    let pem = pem::parse(std::fs::read(certificate).unwrap()).unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(pem.into_contents().into()).unwrap();
    let mut config = rustls::ClientConfig::builder()
        .with_root_certificates(roots)
        .with_no_client_auth();
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    Arc::new(config)
}
