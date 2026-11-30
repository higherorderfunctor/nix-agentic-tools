//! Starts the real `airlock serve` binary for integration tests: spawn the prepared command,
//! read the announced address from its stdout, and kill and reap it when the guard drops.
use std::{
    io::{BufRead, BufReader},
    net::SocketAddr,
    process::{Child, Command, Stdio},
    sync::mpsc,
    time::Duration,
};

// Reap the child even if an assertion fails.
pub struct Process(pub Child);

impl Drop for Process {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// For CLI and HTTP/2 tests, start a prepared `serve` command and return its kill/reap guard and announced address.
pub fn start(serve: &mut Command) -> (Process, SocketAddr) {
    let child = serve.stdout(Stdio::piped()).spawn().unwrap();
    let mut child = Process(child);
    let stdout = child.0.stdout.take().unwrap();
    let (sender, receiver) = mpsc::channel();
    std::thread::spawn(move || {
        let mut line = String::new();
        BufReader::new(stdout).read_line(&mut line).unwrap();
        let _ = sender.send(line);
    });
    let line = receiver
        .recv_timeout(Duration::from_secs(3))
        .expect("readiness output");
    let address: SocketAddr = line
        .trim()
        .strip_prefix("airlock listening on ")
        .expect("reported bound address")
        .parse()
        .unwrap();
    (child, address)
}
