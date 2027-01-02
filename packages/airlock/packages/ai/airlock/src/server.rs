//! Bound connection handling and shutdown for explicit and transparent ingress.
#[cfg(target_os = "linux")]
mod redirect;

use std::{
    future::Future,
    io,
    net::{IpAddr, SocketAddr},
    time::Duration,
};

use crate::config::Selection;
use std::sync::Arc;
use tokio::{
    net::{TcpListener, TcpStream},
    signal::unix::{SignalKind, signal},
    task::JoinSet,
    time::{Instant, timeout, timeout_at},
};

pub(crate) const HEADER_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_CONNECTIONS: usize = 128;
const PROCESS_SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(10);
const SHUTDOWN_GRACE: Duration = Duration::from_secs(3);

#[derive(Clone, Copy)]
enum Ingress {
    Proxy,
    #[cfg(target_os = "linux")]
    RedirectedTls,
}

/// Run the listener until SIGINT or SIGTERM, including bounded runtime teardown.
pub fn run(listen: SocketAddr, selection: Selection) -> io::Result<()> {
    run_ingress(listen, selection, Ingress::Proxy)
}

/// Serve only selected TLS flows redirected to a specific gateway address.
#[cfg(target_os = "linux")]
pub fn run_transparent(listen: SocketAddr, selection: Selection) -> io::Result<()> {
    if selection.interceptor().is_none() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "transparent TLS requires an interception selection",
        ));
    }
    let ip = listen.ip().to_canonical();
    if ip.is_unspecified()
        || ip.is_multicast()
        || matches!(ip, IpAddr::V4(address) if address.is_broadcast())
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "transparent TLS requires a specific unicast listen address",
        ));
    }
    run_ingress(listen, selection, Ingress::RedirectedTls)
}

fn run_ingress(listen: SocketAddr, selection: Selection, ingress: Ingress) -> io::Result<()> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?;
    let result = runtime.block_on(async {
        // Install handlers before announcing readiness so an immediate signal
        // takes the same draining path as one received later.
        let mut interrupt = signal(SignalKind::interrupt())?;
        let mut terminate = signal(SignalKind::terminate())?;
        let listener = match ingress {
            Ingress::Proxy => bind(listen).await?,
            #[cfg(target_os = "linux")]
            Ingress::RedirectedTls => TcpListener::bind(listen).await?,
        };
        println!("airlock listening on {}", listener.local_addr()?);

        serve_ingress(listener, selection, ingress, async {
            tokio::select! {
                _ = interrupt.recv() => {}
                _ = terminate.recv() => {}
            }
        })
        .await
    });
    // Blocking runtime work must not hold the process open indefinitely.
    runtime.shutdown_timeout(PROCESS_SHUTDOWN_TIMEOUT);
    result
}

#[derive(Debug, thiserror::Error)]
#[error("listen address must be loopback")]
pub struct NonLoopback;

/// Check the listen address before accepting a config file or binding a socket.
pub(crate) fn require_loopback(host: IpAddr) -> Result<(), NonLoopback> {
    if host.is_loopback() {
        Ok(())
    } else {
        Err(NonLoopback)
    }
}

/// Bind an IP loopback address; wildcard and external listeners are rejected.
pub async fn bind(listen: SocketAddr) -> io::Result<TcpListener> {
    require_loopback(listen.ip())
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    TcpListener::bind(listen).await
}

/// Own all accepted connections and drain them for at most three seconds.
pub async fn serve(
    listener: TcpListener,
    selection: Selection,
    shutdown: impl Future<Output = ()>,
) -> io::Result<()> {
    serve_ingress(listener, selection, Ingress::Proxy, shutdown).await
}

async fn serve_ingress(
    listener: TcpListener,
    selection: Selection,
    ingress: Ingress,
    shutdown: impl Future<Output = ()>,
) -> io::Result<()> {
    let selection = Arc::new(selection);
    let mut connections = JoinSet::new();
    tokio::pin!(shutdown);

    let result = loop {
        tokio::select! {
            biased;

            () = &mut shutdown => break Ok(()),
            completed = connections.join_next(), if !connections.is_empty() => {
                if let Some(Err(error)) = completed {
                    break Err(io::Error::other(error));
                }
            }
            accepted = listener.accept(), if connections.len() < MAX_CONNECTIONS => {
                match accepted {
                    Ok((socket, _)) => {
                        let selection = Arc::clone(&selection);
                        connections.spawn(async move {
                            match ingress {
                                Ingress::Proxy => connection(socket, selection).await,
                                #[cfg(target_os = "linux")]
                                Ingress::RedirectedTls => redirect::serve(socket, &selection).await,
                            }
                        });
                    }
                    Err(error) => break Err(error),
                }
            }
        }
    };

    drop(listener);
    if timeout(SHUTDOWN_GRACE, async {
        while connections.join_next().await.is_some() {}
    })
    .await
    .is_err()
    {
        connections.abort_all();
        while connections.join_next().await.is_some() {}
    }
    result
}

// Detection and the first request share one header deadline, so a client
// cannot hold a connection slot by sending its first bytes slowly.
async fn connection(socket: TcpStream, selection: Arc<Selection>) {
    let deadline = Instant::now() + HEADER_TIMEOUT;
    let Ok(Ok((socket, http2))) =
        timeout_at(deadline, crate::client::protocol::detect(socket)).await
    else {
        return;
    };
    if http2 {
        crate::client::http2::serve(socket, deadline, selection).await;
    } else {
        crate::client::http1::serve(socket, deadline, HEADER_TIMEOUT, &selection).await;
    }
}
