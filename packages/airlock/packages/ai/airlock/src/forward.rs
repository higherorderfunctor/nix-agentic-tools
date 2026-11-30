// cspell:words thiserror
//! Absolute-form `http://` requests: validate the target and stream each
//! exchange over one upstream connection owned by the downstream connection.
use hyper::{Request, Response, body::Incoming, client::conn::http1, header::HeaderValue};
use hyper_util::rt::TokioIo;
use thiserror::Error;
use tokio::{
    task::JoinHandle,
    time::{error::Elapsed, timeout},
};

use crate::{
    http::{
        authority::{ConnectTarget, TargetError},
        message::{MessageError, RelayBody, prepare_request, prepare_response},
    },
    upstream::{CONNECT_TIMEOUT, UpstreamError, connect_upstream},
};

#[derive(Debug, Error)]
pub(crate) enum ForwardError {
    #[error(transparent)]
    Target(#[from] TargetError),
    #[error(transparent)]
    Message(#[from] MessageError),
    #[error(transparent)]
    Setup(#[from] SetupError),
    #[error(transparent)]
    TimedOut(#[from] Elapsed),
    #[error(transparent)]
    Request(#[from] hyper::Error),
}

#[derive(Debug, Error)]
pub(crate) enum SetupError {
    #[error(transparent)]
    Connect(#[from] UpstreamError),
    #[error(transparent)]
    Handshake(#[from] hyper::Error),
}

/// HTTP/1 serves serial exchanges; only the current target's sender is cached.
pub(crate) struct Forwarder {
    current: Option<Upstream>,
}

impl Forwarder {
    pub(crate) fn new() -> Self {
        Self { current: None }
    }

    pub(crate) async fn forward(
        &mut self,
        request: Request<Incoming>,
    ) -> Result<Response<RelayBody>, ForwardError> {
        let (authority, target) = ConnectTarget::http(request.uri())?;
        let authority = authority.as_str().to_owned();
        let mut request = prepare_request(request)?;
        request.headers_mut().insert(
            hyper::header::HOST,
            HeaderValue::from_str(&authority).expect("validated authority is header-safe"),
        );
        *request.uri_mut() = request
            .uri()
            .path_and_query()
            .expect("absolute URI has a path")
            .clone()
            .into();

        let method = request.method().clone();
        // Taking ownership drops (and aborts) the driver on any failed exchange.
        let mut upstream = if let Some(current) = &mut self.current
            && current.authority == authority
            && current.sender.ready().await.is_ok()
        {
            self.current.take().expect("current sender")
        } else {
            self.current = None;
            timeout(CONNECT_TIMEOUT, Upstream::open(authority, target)).await??
        };
        let response = upstream.sender.send_request(request).await?;
        let response = prepare_response(response, &method)?;
        self.current = Some(upstream);
        Ok(response)
    }
}

struct Upstream {
    authority: String,
    driver: JoinHandle<()>,
    sender: http1::SendRequest<RelayBody>,
}

impl Upstream {
    async fn open(authority: String, target: ConnectTarget) -> Result<Self, SetupError> {
        let socket = connect_upstream(target).await?;
        let (sender, connection) = http1::handshake(TokioIo::new(socket)).await?;
        let driver = tokio::spawn(async move {
            let _ = connection.await;
        });
        Ok(Self {
            authority,
            sender,
            driver,
        })
    }
}

impl Drop for Upstream {
    fn drop(&mut self) {
        // A dropped sender alone can leave the driver reading a stalled body.
        self.driver.abort();
    }
}
