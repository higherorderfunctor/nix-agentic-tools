// cspell:words thiserror
//! Classify the checked CONNECT destination before either protocol replies.
//! Opaque tunnels dial immediately. Interception waits for client SNI.
pub(crate) mod intercept;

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

/// What the driver can do with the checked destination.
pub(crate) enum Prepared<'a> {
    /// Relay bytes to this already-connected socket.
    Opaque(TcpStream),
    /// Let the interceptor check the client hello before dialing this target.
    Selected(&'a intercept::Interceptor, ConnectTarget),
}

/// Open opaque sockets before acceptance; selected tunnels need a client hello first.
pub(crate) async fn prepare<'a>(
    target: &Uri,
    deadline: Instant,
    selection: &'a Selection,
) -> Result<Prepared<'a>, PrepareError> {
    let target = ConnectTarget::parse(target)?;
    if let Some(policy) = selection
        .interceptor()
        .filter(|policy| policy.contains(&target))
    {
        return Ok(Prepared::Selected(policy, target));
    }
    Ok(Prepared::Opaque(
        timeout_at(deadline, connect_upstream(target)).await??,
    ))
}

impl Prepared<'_> {
    /// Both drivers own this future until the exchange finishes or the client resets.
    pub(crate) async fn relay(
        self,
        mut client: impl AsyncRead + AsyncWrite + Unpin + Send + 'static,
    ) {
        match self {
            Self::Opaque(mut upstream) => {
                let _ = tokio::io::copy_bidirectional(&mut client, &mut upstream).await;
            }
            Self::Selected(policy, target) => {
                if let Err(error) = policy.relay(client, target).await {
                    eprintln!("airlock: selected CONNECT: {error}");
                }
            }
        }
    }
}
