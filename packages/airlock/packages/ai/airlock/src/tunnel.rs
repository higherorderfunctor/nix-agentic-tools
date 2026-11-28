// cspell:words thiserror
//! CONNECT tunnel steps both HTTP versions share: `prepare` checks the target
//! and connects upstream before the client gets any reply, and `relay` copies
//! bytes between the client stream and that upstream.
use std::{io, time::Duration};

use crate::{
    http::authority::{ConnectTarget, TargetError},
    upstream::{UpstreamError, connect_upstream},
};
use hyper::Uri;
use thiserror::Error;
use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::TcpStream,
    time::{Instant, error::Elapsed, timeout_at},
};

const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

/// Why a driver cannot accept CONNECT; only the reply layer chooses the public message.
#[derive(Debug, Error)]
pub(crate) enum PrepareError {
    #[error("invalid CONNECT target")]
    InvalidTarget {
        #[source]
        source: TargetError,
    },
    #[error("could not connect to upstream")]
    Connect {
        #[source]
        source: UpstreamError,
    },
    #[error("CONNECT deadline expired")]
    TimedOut {
        #[source]
        source: Elapsed,
    },
}

/// Start the same setup budget for both drivers, before either polls the dial.
pub(crate) fn connect_deadline() -> Instant {
    Instant::now() + CONNECT_TIMEOUT
}

/// Validate the target and open its socket before either driver accepts the tunnel.
pub(crate) async fn prepare(target: &Uri, deadline: Instant) -> Result<TcpStream, PrepareError> {
    let target =
        ConnectTarget::parse(target).map_err(|source| PrepareError::InvalidTarget { source })?;
    timeout_at(deadline, connect_upstream(target))
        .await
        .map_err(|source| PrepareError::TimedOut { source })?
        .map_err(|source| PrepareError::Connect { source })
}

/// Copy bytes both ways until both sides have closed, so one side's
/// half-close still lets the other finish sending.
pub(crate) async fn relay(
    mut client: impl AsyncRead + AsyncWrite + Unpin,
    mut upstream: TcpStream,
) -> io::Result<()> {
    tokio::io::copy_bidirectional(&mut client, &mut upstream).await?;
    Ok(())
}
