// cspell:words thiserror
//! CONNECT tunnel steps both HTTP versions share: `prepare` checks the target
//! and connects upstream before the client gets any reply, and `relay` copies
//! bytes between the client stream and that upstream.
// HTTP/1 wiring in PR #4021 supplies the first production relay caller.
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) mod intercept;
use std::io;

use crate::{
    config::Selection,
    http::authority::{ConnectTarget, TargetError},
    upstream::{CONNECT_TIMEOUT, UpstreamError, connect_upstream},
};
use hyper::Uri;
use thiserror::Error;
use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::TcpStream,
    time::{Instant, error::Elapsed, timeout_at},
};

/// Why a driver cannot accept CONNECT; only the reply layer chooses the public message.
#[derive(Debug, Error)]
pub(crate) enum PrepareError {
    #[error("selected destination requires interception")]
    Selected,
    #[error(transparent)]
    InvalidTarget(#[from] TargetError),
    #[error(transparent)]
    Connect(#[from] UpstreamError),
    #[error(transparent)]
    TimedOut(#[from] Elapsed),
}

/// Start the same setup budget for both drivers, before either polls the dial.
pub(crate) fn connect_deadline() -> Instant {
    Instant::now() + CONNECT_TIMEOUT
}

/// Validate the target and open its socket before either driver accepts the tunnel.
pub(crate) async fn prepare(
    target: &Uri,
    deadline: Instant,
    selection: &Selection,
) -> Result<TcpStream, PrepareError> {
    let target = ConnectTarget::parse(target)?;
    if selection.contains(&target) {
        return Err(PrepareError::Selected);
    }
    Ok(timeout_at(deadline, connect_upstream(target)).await??)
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
