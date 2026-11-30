//! Cleartext HTTP/2 connections. `serve` accepts streams up to a limit and
//! runs each as a job: a CONNECT stream becomes a tunnel carried by
//! `TunnelIo`, and any other request gets Airlock's own reply.
use std::{
    future::poll_fn,
    io,
    pin::Pin,
    sync::{Arc, Mutex},
    task::{Context, Poll},
};

use h2::{
    RecvStream, SendStream,
    server::{Connection, SendResponse},
};
use hyper::{Method, Request, Response, body::Bytes};
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    sync::Notify,
    task::JoinSet,
    time::{Instant, timeout_at},
};

use crate::{
    client::{protocol::Prefixed, replies::Reply, until_first_request},
    config::Selection,
    tunnel,
};

const MAX_STREAMS: usize = 32;
// Bytes sent to the client per DATA frame; bounds each copy and the window
// reserved for it.
const MAX_FRAME_CHUNK: usize = 8192;

pub(crate) async fn serve(socket: Prefixed, deadline: Instant, selection: Arc<Selection>) {
    let handshake = h2::server::Builder::new()
        .max_concurrent_streams(MAX_STREAMS as u32)
        .handshake::<_, Bytes>(socket);
    let Ok(Ok(connection)) = timeout_at(deadline, handshake).await else {
        return;
    };
    let started = Notify::new();
    until_first_request(
        &started,
        deadline,
        accept_streams(connection, &started, selection),
    )
    .await;
}

/// Run each accepted stream as a job until the client closes the connection.
async fn accept_streams(
    mut connection: Connection<Prefixed, Bytes>,
    started: &Notify,
    selection: Arc<Selection>,
) {
    let mut jobs = JoinSet::new();
    loop {
        let available = jobs.len() < MAX_STREAMS;
        tokio::select! {
            biased;
            _ = jobs.join_next(), if !jobs.is_empty() => {}
            accepted = poll_fn(|cx| {
                if available { connection.poll_accept(cx) } else {
                    // Continue driving reset/flow-control frames while every
                    // owned job slot is occupied; defer only accepting jobs.
                    match connection.poll_closed(cx) {
                        Poll::Ready(Ok(())) => Poll::Ready(None),
                        Poll::Ready(Err(error)) => Poll::Ready(Some(Err(error))),
                        Poll::Pending => Poll::Pending,
                    }
                }
            }) => match accepted {
                Some(Ok((request, respond))) => {
                    started.notify_one();
                    jobs.spawn(handle(request, respond, selection.clone()));
                }
                _ => break,
            }
        }
    }
    jobs.shutdown().await;
}

/// Send a local reply or keep an accepted CONNECT stream open for its relay.
async fn handle(
    request: Request<RecvStream>,
    mut respond: SendResponse<Bytes>,
    selection: Arc<Selection>,
) {
    if request.method() != Method::CONNECT {
        let _ = send_reply(&mut respond, Reply::route(request.method(), request.uri()));
        return;
    }
    let deadline = tunnel::connect_deadline();
    let prepared = tokio::select! {
        biased;
        _ = poll_fn(|cx| respond.poll_reset(cx)) => return,
        result = tunnel::prepare(request.uri(), deadline, &selection) => result,
    };
    let upstream = match prepared {
        Ok(tunnel::Prepared::Opaque(upstream)) => upstream,
        Ok(tunnel::Prepared::Selected(..)) => {
            let _ = send_reply(
                &mut respond,
                Reply::PrepareFailed(tunnel::PrepareError::Selected),
            );
            return;
        }
        Err(error) => {
            let _ = send_reply(&mut respond, Reply::PrepareFailed(error));
            return;
        }
    };
    let Ok(send) = send_reply(&mut respond, Reply::TunnelAccepted) else {
        return;
    };
    let send = Arc::new(Mutex::new(send));
    let reset = Arc::clone(&send);
    // Watch for a client reset even after the relay ends our side with
    // END_STREAM, or while either copy is blocked.
    tokio::select! {
        biased;
        _ = poll_fn(|cx| reset.lock().unwrap().poll_reset(cx)) => {}
        _ = tunnel::relay(TunnelIo::new(request.into_body(), send), upstream) => {}
    }
}

/// A text reply ends with its DATA frame. CONNECT success has no text and
/// leaves the stream open for tunnel DATA instead.
fn send_reply(
    respond: &mut SendResponse<Bytes>,
    reply: Reply,
) -> Result<SendStream<Bytes>, h2::Error> {
    let opens_tunnel = reply.opens_tunnel();
    let (head, body) = reply.response().into_parts();
    let end_on_headers = !opens_tunnel && body.is_empty();
    let mut send = respond.send_response(Response::from_parts(head, ()), end_on_headers)?;
    if !body.is_empty() {
        send.send_data(body, true)?;
    }
    Ok(send)
}

/// One CONNECT stream as a byte stream: reads take the client's DATA frames,
/// and writes send DATA frames back within the stream's flow-control window.
struct TunnelIo {
    recv: RecvStream,
    // Shared with `handle`, which watches the same stream for a reset.
    send: Arc<Mutex<SendStream<Bytes>>>,
    buffered: Bytes,
    ended: bool,
}

impl TunnelIo {
    fn new(recv: RecvStream, send: Arc<Mutex<SendStream<Bytes>>>) -> Self {
        Self {
            recv,
            send,
            buffered: Bytes::new(),
            ended: false,
        }
    }
}

impl AsyncRead for TunnelIo {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        output: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        if output.remaining() == 0 {
            return Poll::Ready(Ok(()));
        }
        loop {
            if !self.buffered.is_empty() {
                let count = output.remaining().min(self.buffered.len());
                output.put_slice(&self.buffered.split_to(count));
                // Open the client's window only for bytes handed on, so a slow
                // upstream slows the client instead of growing this buffer.
                self.recv
                    .flow_control()
                    .release_capacity(count)
                    .map_err(io::Error::other)?;
                return Poll::Ready(Ok(()));
            }
            match self.recv.poll_data(cx) {
                Poll::Pending => return Poll::Pending,
                Poll::Ready(None) => return Poll::Ready(Ok(())),
                Poll::Ready(Some(Err(error))) => return Poll::Ready(Err(io::Error::other(error))),
                Poll::Ready(Some(Ok(bytes))) => self.buffered = bytes,
            }
        }
    }
}

impl AsyncWrite for TunnelIo {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        if bytes.is_empty() {
            return Poll::Ready(Ok(0));
        }
        let mut send = self.send.lock().unwrap();
        send.reserve_capacity(bytes.len().min(MAX_FRAME_CHUNK));
        match send.poll_capacity(cx) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(None) => Poll::Ready(Err(io::ErrorKind::BrokenPipe.into())),
            Poll::Ready(Some(Err(error))) => Poll::Ready(Err(io::Error::other(error))),
            Poll::Ready(Some(Ok(capacity))) => {
                let count = capacity.min(bytes.len()).min(MAX_FRAME_CHUNK);
                send.send_data(Bytes::copy_from_slice(&bytes[..count]), false)
                    .map_err(io::Error::other)?;
                Poll::Ready(Ok(count))
            }
        }
    }
    fn poll_flush(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
    // The upstream's FIN becomes END_STREAM; the client can keep sending.
    fn poll_shutdown(mut self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
        if !self.ended {
            self.send
                .lock()
                .unwrap()
                .send_data(Bytes::new(), true)
                .map_err(io::Error::other)?;
            self.ended = true;
        }
        Poll::Ready(Ok(()))
    }
}
