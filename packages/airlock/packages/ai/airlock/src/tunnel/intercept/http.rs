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
    Method, Request, Version,
    body::Incoming,
    client::conn::{http1, http2},
    header::{CONNECTION, HOST, HeaderValue, TE, TRANSFER_ENCODING, UPGRADE},
    http::uri::Authority,
    service::service_fn,
};
use hyper_util::rt::{TokioIo, TokioTimer};
use std::{
    convert::Infallible,
    future::{Future, poll_fn},
    num::NonZeroU16,
    pin::Pin,
    sync::{Arc, Mutex as StdMutex, Weak},
    task::Poll,
};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    sync::{Mutex, watch},
    task::JoinSet,
};

#[derive(Debug, thiserror::Error)]
pub(crate) enum InnerError {
    #[error("inner authority does not match the selected destination")]
    Destination,
    #[error(transparent)]
    Header(#[from] hyper::header::ToStrError),
    #[error(transparent)]
    Authority(#[from] hyper::http::uri::InvalidUri),
    #[error(transparent)]
    Target(#[from] crate::http::authority::TargetError),
    #[error(transparent)]
    ForwardedHost(#[from] hyper::header::InvalidHeaderValue),
    #[error(transparent)]
    Message(#[from] MessageError),
    #[error(transparent)]
    Upstream(#[from] hyper::Error),
}

/// Hyper schedules its HTTP/2 socket and body pumps separately from its driver.
/// Only the tunnel owns these tasks; an executor inside a task cannot keep them alive.
#[derive(Default)]
pub(super) struct OriginTasks(Arc<StdMutex<JoinSet<()>>>);

#[derive(Clone)]
struct OriginExecutor {
    tasks: Weak<StdMutex<JoinSet<()>>>,
    pump_progress: watch::Sender<Poll<()>>,
}

impl<F: Future<Output = ()> + Send + 'static> hyper::rt::Executor<F> for OriginExecutor {
    fn execute(&self, future: F) {
        if let Some(tasks) = self.tasks.upgrade() {
            let mut tasks = tasks.lock().unwrap();
            while tasks.try_join_next().is_some() {}
            if !self.pump_progress.is_closed() {
                // During setup, notify connect after the socket pump processes frames.
                let setup = self.pump_progress.clone();
                tasks.spawn(async move {
                    let mut future = std::pin::pin!(future);
                    tokio::select! {
                        () = poll_fn(|cx| {
                            let progress = future.as_mut().poll(cx);
                            let _ = setup.send(progress);
                            progress
                        }) => return,
                        () = setup.closed() => {},
                    }
                    // Dropping the setup receiver stops monitoring, not the pump.
                    future.await;
                });
            } else {
                tasks.spawn(future);
            }
        }
    }
}

enum Sender {
    H1(http1::SendRequest<RelayBody>),
    H2(http2::SendRequest<RelayBody>),
}

pub(super) struct Origin {
    sender: Sender,
    driver: Pin<Box<dyn Future<Output = Result<(), hyper::Error>> + Send>>,
}

impl OriginTasks {
    /// Open an HTTP sender and driver on the negotiated origin stream; for H2, wait for SETTINGS.
    pub(super) async fn connect(
        &self,
        io: impl AsyncRead + AsyncWrite + Unpin + Send + 'static,
        h2: bool,
    ) -> Result<Origin, super::ExchangeError> {
        let io = TokioIo::new(io);
        Ok(if h2 {
            let (progress, mut setup) = watch::channel(Poll::Pending);
            let executor = OriginExecutor {
                tasks: Arc::downgrade(&self.0),
                pump_progress: progress,
            };
            let (sender, driver) = http2::Builder::new(executor)
                .initial_max_send_streams(0)
                .handshake(io)
                .await?;
            // Hyper's sender.ready() only checks for closure. h2 replaces zero
            // with the peer's stream limit when it processes initial SETTINGS.
            while driver.current_max_send_streams() == 0 {
                if setup.changed().await.is_err() || setup.borrow_and_update().is_ready() {
                    return Err(std::io::Error::from(std::io::ErrorKind::UnexpectedEof).into());
                }
            }
            Origin {
                sender: Sender::H2(sender),
                driver: Box::pin(driver),
            }
        } else {
            let (sender, driver) = http1::handshake(io).await?;
            Origin {
                sender: Sender::H1(sender),
                driver: Box::pin(driver),
            }
        })
    }
}

/// Serve inner HTTP/1 on the client TLS stream using only the authenticated origin stream.
pub(super) async fn serve(
    client: impl AsyncRead + AsyncWrite + Unpin + Send + 'static,
    Origin { sender, driver }: Origin,
    host: String,
    port: u16,
) -> Result<(), hyper::Error> {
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

/// Forward an inner request on the authenticated origin sender, returning a cleaned response or typed rejection.
async fn forward(
    request: Request<Incoming>,
    host: &str,
    port: u16,
    sender: &Mutex<Sender>,
) -> Result<ProxyResponse, InnerError> {
    let authority = validated_authority(&request, host, port)?;
    let mut request = prepare_request(request)?;
    let path = request
        .uri()
        .path_and_query()
        .ok_or(InnerError::Destination)?
        .clone();
    let method = request.method().clone();
    let accepts_trailers = request.headers().contains_key(TE);
    let result = match &mut *sender.lock().await {
        Sender::H1(sender) => {
            request
                .headers_mut()
                .insert(HOST, HeaderValue::from_str(authority.as_str())?);
            *request.uri_mut() = path.into();
            sender.ready().await?;
            sender.send_request(request).await?
        }
        Sender::H2(sender) => {
            request.headers_mut().remove(CONNECTION);
            request.headers_mut().remove(TRANSFER_ENCODING);
            request.headers_mut().remove(HOST);
            *request.version_mut() = Version::HTTP_2;
            *request.uri_mut() = hyper::Uri::builder()
                .scheme("https")
                .authority(authority)
                .path_and_query(path)
                .build()
                .map_err(|_| InnerError::Destination)?;
            sender.ready().await?;
            sender.send_request(request).await?
        }
    };
    Ok(prepare_response(result, &method, accepts_trailers)?.map(Either::Right))
}

/// Require both authorities to match. Absolute form supplies the forwarded Host (RFC 9112 §3.2.2).
pub(super) fn validated_authority<B>(
    request: &Request<B>,
    host: &str,
    port: u16,
) -> Result<Authority, InnerError> {
    let matches = |a: &Authority| {
        let target = ConnectTarget::from_authority(a, NonZeroU16::new(443))?;
        if target.dns_destination() == Some((host, port)) {
            Ok(())
        } else {
            Err(InnerError::Destination)
        }
    };
    let uri = request.uri();
    if request.method() == Method::CONNECT
        || request.headers().contains_key(UPGRADE)
        || !(uri.path().starts_with('/') || (request.method() == Method::OPTIONS && uri == "*"))
        || uri.scheme_str().is_some_and(|s| s != "https")
    {
        return Err(InnerError::Destination);
    }
    let mut headers = request.headers().get_all(HOST).iter();
    let header = headers.next().ok_or(InnerError::Destination)?;
    if headers.next().is_some() {
        return Err(InnerError::Destination);
    }
    let header = header.to_str()?.parse()?;
    matches(&header)?;
    match uri.authority() {
        Some(a) => {
            matches(a)?;
            Ok(a.clone())
        }
        None => Ok(header),
    }
}
