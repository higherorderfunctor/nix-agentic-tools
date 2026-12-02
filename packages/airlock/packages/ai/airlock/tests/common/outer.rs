//! Bridge a test TLS client to the outer CONNECT stream.
use super::h2_client;
use h2::SendStream;
use hyper::body::Bytes;
use std::{io, net::SocketAddr, sync::Arc};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::TcpStream,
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
    /// Wait for the H2 peer to acknowledge a PING sent after END_STREAM; H1 shutdown is direct.
    pub async fn wait_for_end_stream(&mut self) {
        if let Some(end) = self.end_stream.take() {
            tokio::time::timeout(super::tls::LIMIT, end)
                .await
                .expect("Http2: no PONG after END_STREAM")
                .expect("Http2 bridge stopped before confirming END_STREAM");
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

/// Return the client-side tunnel I/O and the guard that keeps its H2 relay alive.
/// Dropping the guard ends the H2 stream.
pub async fn connect(address: SocketAddr, target: &str, transport: Transport) -> (BoxIo, Guards) {
    if transport == Transport::Http1 {
        return (
            Box::new(super::tls::connect_tunnel(address, target).await),
            Guards::default(),
        );
    }
    let (client, end_stream) = acknowledged_half_close_client(address).await;
    let (send, mut recv) = client.tunnel(target).await;
    // Shared with `Guards`, so a test can reset the stream itself.
    let send = Arc::new(Mutex::new(send));
    let writer = Arc::clone(&send);
    let (io, bridge) = tokio::io::duplex(8192);
    let (mut read, mut write) = tokio::io::split(bridge);
    // Copy between the duplex end the test holds and the CONNECT stream.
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

/// Forward the single CONNECT stream's frames. PING takes priority over queued DATA
/// in h2, so start the round trip only after the END_STREAM frame is on the socket.
async fn forward_and_confirm_half_close(
    mut input: impl AsyncRead + Unpin,
    mut socket: impl AsyncWrite + Unpin,
    mut ping: h2::PingPong,
    acknowledged: oneshot::Sender<()>,
) -> io::Result<()> {
    let mut preface = [0; 24];
    input.read_exact(&mut preface).await?;
    socket.write_all(&preface).await?;
    loop {
        let mut header = [0; 9];
        input.read_exact(&mut header).await?;
        let length = u32::from_be_bytes([0, header[0], header[1], header[2]]);
        socket.write_all(&header).await?;
        if tokio::io::copy(&mut (&mut input).take(length.into()), &mut socket).await?
            != u64::from(length)
        {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        const DATA: u8 = 0;
        const END_STREAM: u8 = 1;
        if header[3] == DATA && header[4] & END_STREAM != 0 {
            break;
        }
    }
    let forward = async {
        tokio::io::copy(&mut input, &mut socket).await?;
        socket.shutdown().await
    };
    let confirm = async {
        ping.ping(h2::Ping::opaque())
            .await
            .map_err(io::Error::other)?;
        let _ = acknowledged.send(());
        Ok(())
    };
    tokio::try_join!(forward, confirm)?;
    Ok(())
}

/// Keep the H2 driver and its observed socket in one task so dropping the client stops both.
async fn acknowledged_half_close_client(
    address: SocketAddr,
) -> (h2_client::Client, oneshot::Receiver<()>) {
    let (mut socket_read, socket_write) = TcpStream::connect(address).await.unwrap().into_split();
    let (client, wire) = tokio::io::duplex(8192);
    let (wire_read, mut wire_write) = tokio::io::split(wire);
    let (sender, mut connection) = h2::client::handshake(client).await.unwrap();
    let ping = connection.ping_pong().unwrap();
    let (acknowledged, receipt) = oneshot::channel();
    let driver = tokio::spawn(async move {
        let wire = async move {
            tokio::select! {
                _ = forward_and_confirm_half_close(wire_read, socket_write, ping, acknowledged) => {},
                _ = tokio::io::copy(&mut socket_read, &mut wire_write) => {},
            }
        };
        tokio::select! {
            result = &mut connection => result,
            () = wire => connection.await,
        }
    });
    (h2_client::Client { sender, driver }, receipt)
}
