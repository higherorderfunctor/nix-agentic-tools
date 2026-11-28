// cspell:words thiserror
//! Tunnel preparation passes its checked target here. IP addresses go straight
//! to TCP; names go through the bounded resolver before dialing.
mod resolver;

use crate::http::authority::{ConnectTarget, Host};
use std::io;
use thiserror::Error;
use tokio::net::TcpStream;

/// The stage that failed before a tunnel could reach its upstream.
#[derive(Debug, Error)]
pub(crate) enum UpstreamError {
    #[error("could not resolve upstream name")]
    Resolve {
        #[source]
        source: resolver::ResolveError,
    },
    #[error("could not open upstream socket")]
    Dial {
        #[source]
        source: io::Error,
    },
}

/// Open the target's socket, preserving whether lookup or TCP failed.
pub(crate) async fn connect_upstream(target: ConnectTarget) -> Result<TcpStream, UpstreamError> {
    let (host, port) = target.into_parts();
    match host {
        Host::Address(ip) => TcpStream::connect((ip, port)).await,
        Host::Name(name) => {
            let addresses = resolver::lookup(name, port)
                .await
                .map_err(|source| UpstreamError::Resolve { source })?;
            TcpStream::connect(addresses.as_slice()).await
        }
    }
    .map_err(|source| UpstreamError::Dial { source })
}
