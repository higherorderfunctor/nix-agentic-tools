//! Read the pre-NAT TCP destination of sockets delivered by Linux netfilter.
use std::{
    io,
    net::{IpAddr, SocketAddr},
};

use rustix::net::sockopt::{ip_original_dst, ipv6_original_dst};
use tokio::net::TcpStream;

use crate::config::Selection;

pub(super) async fn serve(socket: TcpStream, selection: &Selection) {
    let Some(interceptor) = selection.interceptor() else {
        return;
    };
    let Ok(destination) = original_destination(&socket) else {
        return;
    };
    if let Err(error) = interceptor.relay_redirected(socket, destination).await {
        eprintln!("airlock: redirected TLS: {error}");
    }
}

fn original_destination(socket: &TcpStream) -> io::Result<SocketAddr> {
    let local = socket.local_addr()?;
    let destination = match local.ip().to_canonical() {
        IpAddr::V4(_) => SocketAddr::V4(ip_original_dst(socket)?),
        IpAddr::V6(_) => SocketAddr::V6(ipv6_original_dst(socket)?),
    };
    // Conntrack can report an original destination even for an ordinary connection.
    if (destination.ip(), destination.port()) == (local.ip().to_canonical(), local.port()) {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "connection was not redirected",
        ));
    }
    Ok(destination)
}
