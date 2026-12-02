//! Shared server fixtures.

use std::{io, net::SocketAddr, time::Duration};

use airlock::server;
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::oneshot,
    task::JoinHandle,
    time::{sleep, timeout},
};

pub struct Server {
    pub address: SocketAddr,
    pub shutdown: oneshot::Sender<()>,
    pub task: JoinHandle<io::Result<()>>,
}

pub async fn start() -> Server {
    let listener = server::bind("127.0.0.1:0".parse().unwrap()).await.unwrap();
    let address = listener.local_addr().unwrap();
    let (shutdown, stopped) = oneshot::channel();
    let task = tokio::spawn(server::serve(listener, Default::default(), async {
        let _ = stopped.await;
    }));
    Server {
        address,
        shutdown,
        task,
    }
}

impl Server {
    pub async fn client(&self) -> TcpStream {
        TcpStream::connect(self.address).await.unwrap()
    }

    pub async fn stop(self) {
        self.shutdown.send(()).unwrap();
        timeout(Duration::from_secs(4), self.task)
            .await
            .expect("bounded shutdown")
            .unwrap()
            .unwrap();
    }
}

/// On shutdown, the server must release the listener before draining accepted
/// connections: new connections stop arriving while existing ones get the grace
/// period to finish. Rebinding proves shutdown was observed before the test
/// resumes traffic on an accepted connection.
pub async fn wait_for_listener_release(address: SocketAddr) {
    timeout(Duration::from_secs(1), async {
        loop {
            match server::bind(address).await {
                Ok(_) => break,
                Err(error) if error.kind() == io::ErrorKind::AddrInUse => {
                    sleep(Duration::from_millis(10)).await;
                }
                Err(error) => panic!("could not rebind {address}: {error}"),
            }
        }
    })
    .await
    .expect("listener must be released before active connections finish draining");
}

pub async fn headers(socket: &mut (impl AsyncRead + Unpin)) -> String {
    timeout(Duration::from_secs(2), async {
        let mut bytes = Vec::new();
        while !bytes.ends_with(b"\r\n\r\n") {
            bytes.push(socket.read_u8().await.expect("response header"));
        }
        String::from_utf8(bytes).unwrap()
    })
    .await
    .expect("header deadline")
}

/// Read an HTTP/1 request or response head and its `content-length` body.
#[allow(dead_code)]
pub async fn message(socket: &mut (impl AsyncRead + Unpin)) -> String {
    let mut response = headers(socket).await;
    let length: usize = response
        .lines()
        .find_map(|line| line.strip_prefix("content-length: "))
        .map(|length| length.parse().unwrap())
        .unwrap_or(0);
    let mut body = vec![0; length];
    timeout(Duration::from_secs(2), socket.read_exact(&mut body))
        .await
        .expect("body deadline")
        .unwrap();
    response.push_str(&String::from_utf8(body).unwrap());
    response
}

#[allow(dead_code)]
pub async fn request(socket: &mut TcpStream, method: &str, target: &str) -> String {
    socket
        .write_all(format!("{method} {target} HTTP/1.1\r\nHost: localhost\r\n\r\n").as_bytes())
        .await
        .unwrap();
    message(socket).await
}

/// Release a listening loopback port so a connect attempt is refused on Linux and macOS.
/// A bound socket that never listens is refused on Linux but silently drops the SYN on
/// macOS, so the released port is the portable form despite its small reuse window.
#[allow(dead_code)]
pub async fn closed_loopback_address() -> SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    drop(listener);
    address
}
