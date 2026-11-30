// cspell:words thiserror
//! Serve only inner HTTP/1 requests addressed to this authenticated origin.
use crate::{
    client::replies::Reply,
    http::{
        authority::ConnectTarget,
        message::{MessageError, ProxyResponse, RelayBody, prepare_request, prepare_response},
    },
};
use http_body_util::Either;
use hyper::{
    Method, Request,
    body::Incoming,
    client::conn::http1::SendRequest,
    header::{HOST, HeaderValue, UPGRADE},
    http::uri::Authority,
    service::service_fn,
};
use hyper_util::rt::{TokioIo, TokioTimer};
use std::{convert::Infallible, num::NonZeroU16};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    sync::Mutex,
};

#[derive(Debug, thiserror::Error)]
pub(crate) enum InnerError {
    #[error("inner authority does not match the selected destination")]
    Destination,
    #[error(transparent)]
    Message(#[from] MessageError),
    #[error(transparent)]
    Upstream(#[from] hyper::Error),
}

/// Serve inner HTTP/1 on the client TLS stream using only the authenticated origin stream.
pub(super) async fn serve(
    client: impl AsyncRead + AsyncWrite + Unpin + Send + 'static,
    origin: impl AsyncRead + AsyncWrite + Unpin + Send + 'static,
    host: String,
    port: u16,
) -> Result<(), hyper::Error> {
    let (sender, driver) = hyper::client::conn::http1::handshake(TokioIo::new(origin)).await?;
    let sender = Mutex::new(sender);
    let service = service_fn(|request| async {
        Ok::<_, Infallible>(match forward(request, &host, port, &sender).await {
            Ok(response) => response,
            Err(error) => Reply::InnerFailed(error).proxy_response(),
        })
    });
    let downstream = hyper::server::conn::http1::Builder::new()
        .timer(TokioTimer::new())
        .header_read_timeout(crate::server::HEADER_TIMEOUT)
        .half_close(true)
        .serve_connection(TokioIo::new(client), service);
    tokio::pin!(downstream);
    // When the origin closes, finish writing its last response without accepting another request.
    tokio::select! {
        result = &mut downstream => result,
        result = driver => {
            downstream.as_mut().graceful_shutdown();
            result.and(downstream.await)
        }
    }
}

async fn forward(
    request: Request<Incoming>,
    host: &str,
    port: u16,
    sender: &Mutex<SendRequest<RelayBody>>,
) -> Result<ProxyResponse, InnerError> {
    let authority = original_authority(&request, host, port).ok_or(InnerError::Destination)?;
    let mut request = prepare_request(request)?;
    request.headers_mut().insert(HOST, authority);
    *request.uri_mut() = request
        .uri()
        .path_and_query()
        .ok_or(InnerError::Destination)?
        .clone()
        .into();
    let method = request.method().clone();
    let mut sender = sender.lock().await;
    sender.ready().await?;
    let result = sender.send_request(request).await?;
    Ok(prepare_response(result, &method)?.map(Either::Right))
}

/// Require both authorities to match. Absolute form supplies the forwarded Host (RFC 9112 §3.2.2).
pub(super) fn original_authority<B>(
    request: &Request<B>,
    host: &str,
    port: u16,
) -> Option<HeaderValue> {
    let matches = |a: &Authority| {
        ConnectTarget::from_authority(a, NonZeroU16::new(443))
            .is_ok_and(|t| t.dns_destination() == Some((host, port)))
    };
    let uri = request.uri();
    if request.method() == Method::CONNECT
        || request.headers().contains_key(UPGRADE)
        || !(uri.path().starts_with('/') || (request.method() == Method::OPTIONS && uri == "*"))
        || uri.scheme_str().is_some_and(|s| s != "https")
    {
        return None;
    }
    let mut headers = request.headers().get_all(HOST).iter();
    let header = headers.next()?;
    if headers.next().is_some() || !matches(&header.to_str().ok()?.parse().ok()?) {
        return None;
    }
    match uri.authority() {
        Some(a) if matches(a) => HeaderValue::from_str(a.as_str()).ok(),
        Some(_) => None,
        None => Some(header.clone()),
    }
}
