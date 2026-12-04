// cspell:words thiserror
//! Tunnel preparation passes its checked target here. IP addresses go straight
//! to TCP; names go through the bounded resolver before dialing.
mod resolver;

use crate::http::authority::{ConnectTarget, Host};
use std::{io, time::Duration};
use thiserror::Error;
use tokio::net::TcpStream;

pub(crate) const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

/// The stage that failed before a tunnel could reach its upstream.
#[derive(Debug, Error)]
pub(crate) enum UpstreamError {
    #[error(transparent)]
    Resolve(#[from] resolver::ResolveError),
    #[error(transparent)]
    Dial(#[from] io::Error),
    #[cfg(target_os = "linux")]
    #[error("original destination does not resolve from the selected TLS name")]
    Destination,
}

/// Open the target's socket, preserving whether lookup or TCP failed.
pub(crate) async fn connect_upstream(target: ConnectTarget) -> Result<TcpStream, UpstreamError> {
    let (host, port) = target.into_parts();
    let stream = match host {
        Host::Address(ip) => TcpStream::connect((ip, port)).await,
        Host::Name(name) => {
            let addresses = resolver::lookup(name, port).await?;
            TcpStream::connect(addresses.as_slice()).await
        }
    }?;
    Ok(stream)
}

/// Check that the gateway resolver authorizes the captured address for the TLS
/// name, then dial that exact address without a second lookup.
#[cfg(target_os = "linux")]
pub(crate) async fn connect_redirected(
    name: &str,
    destination: std::net::SocketAddr,
) -> Result<TcpStream, UpstreamError> {
    let addresses = resolver::lookup(name.to_owned(), destination.port()).await?;
    if !addresses.contains(&destination) {
        return Err(UpstreamError::Destination);
    }
    Ok(TcpStream::connect(destination).await?)
}
