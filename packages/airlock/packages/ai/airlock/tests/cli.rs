#[path = "common/process.rs"]
mod process;

use std::{
    io::{BufRead, BufReader, Read, Write},
    net::{SocketAddr, TcpStream},
    process::{Child, Stdio},
    sync::mpsc,
    time::{Duration, Instant},
};

use process::command;

// Reap the child even if an assertion fails.
struct Process(Child);

impl Drop for Process {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
fn generated_help_describes_each_command() {
    // Each command takes a different help dispatch path.
    let rows: &[(&[&str], &[&str])] = &[
        (&["--help"], &["Usage:", "--version", "serve", "ca"]),
        (
            &["serve", "--help"],
            &["--config <FILE>", "--listen", "127.0.0.1:8318"],
        ),
        (&["ca", "--help"], &["init"]),
        (&["ca", "init", "--help"], &["--instance <NAME>", "default"]),
    ];
    for &(arguments, expected) in rows {
        let output = command().args(arguments).output().unwrap();
        assert!(output.status.success(), "{arguments:?}: {output:?}");
        assert!(output.stderr.is_empty(), "{arguments:?}: {output:?}");
        let stdout = String::from_utf8(output.stdout).unwrap();
        for &text in expected {
            assert!(stdout.contains(text), "{arguments:?}: {stdout}");
        }
    }
}

#[test]
fn cli_rejects_invalid_commands_and_listen_addresses() {
    let rows: &[(&[&str], &str)] = &[
        // A missing command must not launch the default listener.
        (&[], "Usage: airlock"),
        (&["unknown"], "unrecognized subcommand 'unknown'"),
        // Serve must not ignore unknown options, missing values or a trailing operand.
        (&["serve", "--unknown"], "unexpected argument '--unknown'"),
        (&["serve", "--listen"], "a value is required for '--listen"),
        (
            &["serve", "--listen", "127.0.0.1:0", "extra"],
            "unexpected argument 'extra'",
        ),
        (&["serve", "--config"], "a value is required for '--config"),
        (
            &["serve", "--config", "file", "--listen", "127.0.0.1:0"],
            "cannot be used with",
        ),
        // The CLI accepts numeric addresses only, then passes them to the bind guard.
        (
            &["serve", "--listen", "localhost:8318"],
            "invalid value 'localhost:8318' for '--listen",
        ),
        (
            &["serve", "--listen", "0.0.0.0:0"],
            "listen address must be loopback",
        ),
        // CA subcommands must reject missing and unexpected arguments.
        (&["ca"], "Usage: airlock ca"),
        (
            &["ca", "rotate", "unused"],
            "unrecognized subcommand 'rotate'",
        ),
        (&["ca", "init", "unused"], "unexpected argument 'unused'"),
        (
            &["ca", "init", "--instance"],
            "a value is required for '--instance",
        ),
    ];
    for &(arguments, diagnostic) in rows {
        let output = command().args(arguments).output().unwrap();
        let stderr = String::from_utf8(output.stderr).unwrap();
        assert!(!output.status.success(), "{arguments:?}: {stderr}");
        assert!(stderr.contains(diagnostic), "{arguments:?}: {stderr}");
    }
}

// Reject names that could escape the instance directory or violate the name format.
#[test]
fn ca_init_refuses_instance_names_that_are_not_one_plain_component() {
    for name in [
        "",
        ".",
        "..",
        "../escape",
        "a/b",
        "/absolute",
        "dotted.name",
        "space name",
    ] {
        let output = command()
            .args(["ca", "init", "--instance", name])
            .output()
            .unwrap();
        let stderr = String::from_utf8(output.stderr).unwrap();
        assert!(!output.status.success(), "{name:?}: {stderr}");
        assert!(
            stderr.contains(&format!("invalid value '{name}' for '--instance <NAME>'"))
                && stderr.contains("one or more ASCII letters, digits, `_` or `-`"),
            "{name:?}: {stderr}"
        );
    }
}

#[test]
fn malformed_config_exits_with_the_file_and_parse_error() {
    let mut file = tempfile::NamedTempFile::new().unwrap();
    file.write_all(b"{]").unwrap();
    let output = command()
        .args(["serve", "--config"])
        .arg(file.path())
        .output()
        .unwrap();
    let stderr = String::from_utf8(output.stderr).unwrap();
    assert_eq!(output.status.code(), Some(1), "{stderr}");
    assert!(
        stderr.contains(file.path().to_str().unwrap()) && stderr.contains("key must be a string"),
        "{stderr}"
    );
}

#[test]
fn serve_reports_readiness_and_exits_cleanly_on_both_signals() {
    for (signal, option, expected_ip) in [
        (
            libc::SIGINT,
            "--listen",
            std::net::IpAddr::from([127, 0, 0, 1]),
        ),
        (
            libc::SIGTERM,
            "--config",
            std::net::IpAddr::from(std::net::Ipv6Addr::LOCALHOST),
        ),
    ] {
        let mut config = tempfile::NamedTempFile::new().unwrap();
        let mut serve = command();
        serve
            .arg("serve")
            .env_remove("AIRLOCK_HOME")
            .env_remove("XDG_RUNTIME_DIR");
        if option == "--config" {
            config
                .write_all(br#"{"listen":{"host":"::1","port":0}}"#)
                .unwrap();
            serve.arg(option).arg(config.path());
        } else {
            serve.args([option, "127.0.0.1:0"]);
        }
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
        assert_eq!(address.ip(), expected_ip);
        let mut socket = TcpStream::connect(address).unwrap();
        socket
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        socket
            .write_all(b"GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            .unwrap();
        let mut response = String::new();
        socket.read_to_string(&mut response).unwrap();
        assert!(response.starts_with("HTTP/1.1 200 "), "{response}");
        // SAFETY: the child is alive, and this sends a standard termination
        // signal to that child's process ID, without dereferencing pointers.
        assert_eq!(
            unsafe { libc::kill(child.0.id() as libc::pid_t, signal) },
            0
        );
        let deadline = Instant::now() + Duration::from_secs(4);
        loop {
            if let Some(status) = child.0.try_wait().unwrap() {
                assert!(status.success(), "signal {signal}: {status}");
                break;
            }
            assert!(
                Instant::now() < deadline,
                "shutdown after signal {signal} exceeded deadline"
            );
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}
