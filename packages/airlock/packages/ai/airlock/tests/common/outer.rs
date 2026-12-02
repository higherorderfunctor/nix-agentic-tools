//! Bridge a test TLS client to the outer CONNECT stream.
use super::h2_client;
use h2::SendStream;
use hyper::body::Bytes;
use std::{io, net::SocketAddr, sync::Arc};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::{Mutex, oneshot},
    task::JoinHandle,
};

pub trait Io: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Io for T {}
pub type BoxIo = Box<dyn Io>;

/// Keeps an HTTP/2 outer tunnel open; dropping it resets the CONNECT stream
/// and stops the client. An HTTP/1 tunnel needs no guard.
#[derive(Default)]
pub struct Guards {
    // Dropped with the guard, which stops the HTTP/2 connection driver.
    _client: Option<h2_client::Client>,
    relay: Option<JoinHandle<()>>,
    end_stream: Option<oneshot::Receiver<()>>,
    pub reset: Option<Arc<Mutex<SendStream<Bytes>>>>,
}
impl Drop for Guards {
    fn drop(&mut self) {
        // A busy relay holds the lock; aborting it below still resets the
        // stream, because h2 cancels a stream whose handles are all dropped.
        if let Some(send) = &self.reset
            && let Ok(mut send) = send.try_lock()
        {
            send.send_reset(h2::Reason::CANCEL);
        }
        if let Some(relay) = &self.relay {
            relay.abort();
        }
    }
}

/// Outer protocol for the same TLS exchange.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Transport {
    Http1,
    Http2,
}
pub const TRANSPORTS: [Transport; 2] = [Transport::Http1, Transport::Http2];

impl Guards {
    /// Wait until the H2 bridge has submitted END_STREAM; H1 shutdown is direct.
    pub async fn wait_for_end_stream(&mut self) {
        if let Some(end) = self.end_stream.take() {
            tokio::time::timeout(super::tls::LIMIT, end)
                .await
                .expect("Http2 END_STREAM deadline")
                .expect("Http2 bridge stopped before END_STREAM");
        }
    }
}

/// Give cancellation tests a TCP reset on drop, or an explicit H2 reset handle.
pub async fn resettable(
    address: SocketAddr,
    target: &str,
    transport: Transport,
) -> (BoxIo, Guards) {
    if transport == Transport::Http1 {
        let socket = super::tls::connect_tunnel(address, target).await;
        socket.set_zero_linger().unwrap();
        (Box::new(socket), Guards::default())
    } else {
        connect(address, target, transport).await
    }
}

pub async fn connect(address: SocketAddr, target: &str, transport: Transport) -> (BoxIo, Guards) {
    if transport == Transport::Http1 {
        return (
            Box::new(super::tls::connect_tunnel(address, target).await),
            Guards::default(),
        );
    }
    let client = h2_client::Client::connect(address).await;
    let (send, mut recv) = client.tunnel(target).await;
    // Shared with `Guards`, so a test can reset the stream itself.
    let send = Arc::new(Mutex::new(send));
    let writer = Arc::clone(&send);
    let (io, bridge) = tokio::io::duplex(8192);
    let (mut read, mut write) = tokio::io::split(bridge);
    // Copy between the duplex end the test holds and the CONNECT stream.
    let (submitted, end_stream) = oneshot::channel();
    let relay = tokio::spawn(async move {
        let upload = async {
            let mut buffer = [0; 8192];
            loop {
                let count = read.read(&mut buffer).await?;
                let mut writer = writer.lock().await;
                if count == 0 {
                    writer
                        .send_data(Bytes::new(), true)
                        .map_err(io::Error::other)?;
                    let _ = submitted.send(());
                    return Ok::<_, io::Error>(());
                }
                h2_client::write(&mut writer, Bytes::copy_from_slice(&buffer[..count]))
                    .await
                    .map_err(io::Error::other)?;
            }
        };
        let download = async {
            while let Some(bytes) = recv.data().await {
                let bytes = bytes.map_err(io::Error::other)?;
                write.write_all(&bytes).await?;
                recv.flow_control()
                    .release_capacity(bytes.len())
                    .map_err(io::Error::other)?;
            }
            write.shutdown().await
        };
        let _ = tokio::try_join!(upload, download);
    });
    (
        Box::new(io),
        Guards {
            _client: Some(client),
            relay: Some(relay),
            reset: Some(send),
            end_stream: Some(end_stream),
        },
    )
}
