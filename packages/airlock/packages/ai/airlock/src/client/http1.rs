//! HTTP/1.1 connections. hyper reads each request and `handle` answers it.
//! Once a CONNECT is accepted, `serve` runs its tunnel on this connection's
//! task after hyper hands over the raw socket.
use std::{convert::Infallible, io, os::fd::AsFd, sync::Arc, time::Duration};

use http_body_util::Either;
use hyper::{
    Method, Request, body::Incoming, server::conn::http1, service::service_fn, upgrade::OnUpgrade,
};
use hyper_util::rt::{TokioIo, TokioTimer};
use tokio::{
    io::Interest,
    net::TcpStream,
    sync::{Mutex, Notify, mpsc},
    time::Instant,
};

use crate::{
    client::{protocol::Prefixed, replies::Reply, until_first_request},
    config::Selection,
    forward::Forwarder,
    http::message::ProxyResponse,
    tunnel,
};

pub(crate) async fn serve(
    socket: Prefixed,
    deadline: Instant,
    header_timeout: Duration,
    selection: &Selection,
) {
    let Ok(monitor) = error_monitor(socket.socket()) else {
        return;
    };
    // The service must return the `200` before the client socket is upgraded,
    // so it cannot run the relay itself. It sends the pending tunnel back here.
    let (sender, mut receiver) = mpsc::channel(1);
    // Hyper calls its service through &self, even though HTTP/1 exchanges are serial.
    let forwarder = Mutex::new(Forwarder::new());
    let started = Arc::new(Notify::new());
    let observed = Arc::clone(&started);
    let service = service_fn(|request| {
        observed.notify_one();
        handle(request, sender.clone(), &forwarder, selection)
    });
    let connection = http1::Builder::new()
        .timer(TokioTimer::new())
        .header_read_timeout(header_timeout)
        .half_close(true)
        .serve_connection(TokioIo::new(socket), service)
        .with_upgrades();
    // Hyper can stop reading while a pipelined request is buffered, so it would
    // not see a reset.
    let result = tokio::select! {
        result = until_first_request(&started, deadline, connection) => result,
        () = transport_error(&monitor) => return,
    };
    drop(forwarder);
    drop(sender);
    let Some(result) = result else {
        return;
    };
    if result.is_ok()
        && let Some(pending) = receiver.recv().await
    {
        // A relay blocked writing to a slow upstream stops reading the client,
        // so a client reset must end it here too.
        tokio::select! {
            _ = pending.relay() => {},
            () = transport_error(&monitor) => {},
        }
    }
}

/// A second handle on the client socket that only watches for transport
/// errors while hyper owns the first.
fn error_monitor(socket: &TcpStream) -> io::Result<TcpStream> {
    let duplicate = socket.as_fd().try_clone_to_owned()?;
    TcpStream::from_std(std::net::TcpStream::from(duplicate))
}

// A plain FIN is not an error: it stays a half-close.
async fn transport_error(monitor: &TcpStream) {
    while monitor
        .ready(Interest::ERROR)
        .await
        .is_ok_and(|ready| !ready.is_error())
    {}
}

/// An accepted CONNECT waiting for hyper to hand over the client socket.
struct PendingTunnel<'a> {
    upgrade: OnUpgrade,
    upstream: tunnel::Prepared<'a>,
}

impl PendingTunnel<'_> {
    // `serve` awaits this future instead of spawning it, so a live tunnel
    // still counts against the connection limit and gets the same shutdown
    // grace, then abort, as any other connection.
    async fn relay(self) {
        let Ok(upgraded) = self.upgrade.await else {
            return;
        };
        let client = TokioIo::new(upgraded);
        match self.upstream {
            tunnel::Prepared::Opaque(socket) => {
                let _ = tunnel::relay(client, socket).await;
            }
            tunnel::Prepared::Selected(policy, target) => {
                if let Err(error) = policy.relay(client, target).await {
                    eprintln!("airlock: selected CONNECT: {error}");
                }
            }
        }
    }
}

/// Prepare the upstream before registering the pending upgrade with hyper.
async fn open_tunnel(
    mut request: Request<Incoming>,
    deadline: Instant,
    selection: &Selection,
) -> Result<PendingTunnel<'_>, tunnel::PrepareError> {
    let upstream = tunnel::prepare(request.uri(), deadline, selection).await?;
    Ok(PendingTunnel {
        upgrade: hyper::upgrade::on(&mut request),
        upstream,
    })
}

/// Hand accepted tunnels to the connection task and return the HTTP/1 reply.
async fn handle<'a>(
    request: Request<Incoming>,
    sender: mpsc::Sender<PendingTunnel<'a>>,
    forwarder: &Mutex<Forwarder>,
    selection: &'a Selection,
) -> Result<ProxyResponse, Infallible> {
    let reply = if request.method() == Method::CONNECT {
        match open_tunnel(request, tunnel::connect_deadline(), selection).await {
            Err(error) => Reply::PrepareFailed(error),
            Ok(pending) => {
                if sender.send(pending).await.is_ok() {
                    Reply::TunnelAccepted
                } else {
                    // The connection normally owns the receiver throughout this call. If it
                    // is gone, no relay can run: refuse the tunnel instead of panicking.
                    Reply::TunnelClosed
                }
            }
        }
    } else if request.uri().scheme().is_some() || request.uri().authority().is_some() {
        match forwarder.lock().await.forward(request).await {
            Ok(response) => return Ok(response.map(Either::Right)),
            Err(error) => Reply::ForwardFailed(error),
        }
    } else {
        Reply::route(request.method(), request.uri())
    };
    Ok(reply.proxy_response())
}
