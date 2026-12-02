use h2::{RecvStream, SendStream, client::SendRequest};
use hyper::{Request, Response, StatusCode, Version, body::Bytes};
use std::{future::poll_fn, net::SocketAddr, time::Duration};
use tokio::{net::TcpStream, task::JoinHandle, time::timeout};

pub struct Client {
    pub sender: SendRequest<Bytes>,
    pub driver: JoinHandle<Result<(), h2::Error>>,
}

impl Drop for Client {
    fn drop(&mut self) {
        self.driver.abort();
    }
}

impl Client {
    // The TLS tests use an observed driver instead of this direct TCP client.
    #[allow(dead_code)]
    pub async fn connect(address: SocketAddr) -> Self {
        let socket = TcpStream::connect(address).await.unwrap();
        let (sender, connection) = h2::client::handshake(socket).await.unwrap();
        Self {
            sender,
            driver: tokio::spawn(connection),
        }
    }

    pub async fn open_tunnel(
        &self,
        target: impl ToString,
    ) -> (h2::client::ResponseFuture, SendStream<Bytes>) {
        let mut sender = self.sender.clone().ready().await.unwrap();
        let request = Request::builder()
            .method("CONNECT")
            .uri(target.to_string())
            .version(Version::HTTP_2)
            .body(())
            .unwrap();
        sender.send_request(request, false).unwrap()
    }

    pub async fn request_tunnel(
        &self,
        target: impl ToString,
    ) -> (SendStream<Bytes>, Response<RecvStream>) {
        let (response, send) = self.open_tunnel(target).await;
        let response = timeout(Duration::from_secs(2), response)
            .await
            .unwrap()
            .unwrap();
        (send, response)
    }

    pub async fn tunnel(&self, target: impl ToString) -> (SendStream<Bytes>, RecvStream) {
        let (send, response) = self.request_tunnel(target).await;
        assert_eq!(response.status(), StatusCode::OK);
        (send, response.into_body())
    }
}

pub async fn write(send: &mut SendStream<Bytes>, mut bytes: Bytes) -> Result<(), h2::Error> {
    while !bytes.is_empty() {
        send.reserve_capacity(bytes.len());
        let capacity = poll_fn(|cx| send.poll_capacity(cx))
            .await
            .ok_or(h2::Reason::STREAM_CLOSED)??;
        let count = capacity.min(bytes.len());
        send.send_data(bytes.split_to(count), false)?;
    }
    Ok(())
}
