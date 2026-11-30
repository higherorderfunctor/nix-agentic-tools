#[path = "common/private_root.rs"]
mod private_root;
#[path = "common/process.rs"]
mod process;

use std::{error::Error, fs};

use airlock::config::{Config, ConfigError, SelectionError, TargetError};

#[test]
fn rejects_missing_file_or_non_object_config() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("config.json");
    assert!(matches!(Config::read(&path), Err(ConfigError::Read { .. })));
    fs::write(&path, r#"["127.0.0.1:0"]"#).unwrap();
    assert!(matches!(Config::read(&path), Err(ConfigError::Root { .. })));
}

#[test]
fn rejects_invalid_object_fields_and_trailing_data() {
    let file = tempfile::NamedTempFile::new().unwrap();
    for (input, reason) in [
        (
            r#"{"listen":{"host":"127.0.0.1","port":0},"interception":null}"#,
            "an interception object",
        ),
        (
            r#"{"listen":{"host":"127.0.0.1","port":0},"interception":["/base",["a:443"],"main"]}"#,
            "an interception object",
        ),
        (
            r#"{"listen":{"host":"127.0.0.1","port":0},"extra":{}}"#,
            "unknown field `extra`",
        ),
        ("{}", "missing field `listen`"),
        (r#"{"listen":"127.0.0.1:80"}"#, "a listen object"),
        (r#"{"listen":["127.0.0.1",80]}"#, "a listen object"),
        (
            r#"{"listen":{"host":"localhost","port":80}}"#,
            "invalid IP address",
        ),
        (r#"{"listen":{"port":80}}"#, "missing field `host`"),
        (r#"{"listen":{"host":"::1"}}"#, "missing field `port`"),
        (r#"{"listen":{"host":"::1","port":65536}}"#, "u16"),
        (
            r#"{"listen":{"host":"::1","port":0,"port":80}}"#,
            "duplicate field `port`",
        ),
        (
            r#"{"listen":{"host":"::1","port":0,"extra":0}}"#,
            "unknown field `extra`",
        ),
        (
            r#"{"listen":{"host":"127.0.0.1","port":0},"listen":{"host":"::1","port":0}}"#,
            "duplicate field `listen`",
        ),
        (
            r#"{"listen":{"host":"127.0.0.1","port":0},"interception":{}}"#,
            "missing field `base`",
        ),
        (
            r#"{"listen":{"host":"127.0.0.1","port":0}} trailing"#,
            "trailing characters",
        ),
    ] {
        fs::write(file.path(), input).unwrap();
        let ConfigError::Parse { path, source } = Config::read(file.path()).unwrap_err() else {
            panic!("expected parse error for {input}")
        };
        assert_eq!(path, file.path());
        assert!(source.to_string().contains(reason), "{input}: {source}");
    }
}

#[test]
fn non_loopback_config_error_names_the_file() {
    let file = tempfile::NamedTempFile::new().unwrap();
    fs::write(file.path(), r#"{"listen":{"host":"0.0.0.0","port":0}}"#).unwrap();
    let Err(ConfigError::Listen { path, .. }) = Config::read(file.path()) else {
        panic!("expected non-loopback config error")
    };
    assert_eq!(path, file.path());
}

#[test]
fn partial_ca_refuses_startup_before_bind_without_repair() {
    let Some(root) = private_root::trusted_root() else {
        return;
    };
    let base = airlock::ca::RuntimeBase::home(root.path().into()).unwrap();
    let cert = airlock::ca::init(&base, &"selected".parse().unwrap()).unwrap();
    let original = fs::read(&cert).unwrap();
    let key = cert.with_file_name("ca.key");
    fs::remove_file(&key).unwrap();
    let path = root.path().join("config.json");
    let occupied = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    fs::write(
        &path,
        serde_json::json!({"listen":{"host":"127.0.0.1","port":occupied.local_addr().unwrap().port()}, "interception": {
            "base":root.path(), "instance":"selected", "destinations":["example.test:443"]
        }})
        .to_string(),
    )
    .unwrap();
    let output = process::command()
        .args(["serve", "--config"])
        .arg(&path)
        .output()
        .unwrap();
    assert!(!output.status.success());
    assert!(output.stdout.is_empty());
    let stderr = String::from_utf8(output.stderr).unwrap();
    assert!(stderr.contains(path.to_str().unwrap()), "{stderr}");
    assert!(stderr.contains("ca.key"), "{stderr}");
    assert_eq!(fs::read(cert).unwrap(), original);
    assert!(!key.exists());
}

#[test]
fn selection_rejects_bad_or_duplicate_names_before_opening_ca() {
    let file = tempfile::NamedTempFile::new().unwrap();
    let reject = |names: &[&str]| {
        fs::write(file.path(),serde_json::json!({"listen":{"host":"127.0.0.1","port":0}, "interception":{"base":"/missing", "instance":"main", "destinations":names}}).to_string()).unwrap();
        let Err(error) = Config::read(file.path())
            .unwrap()
            .interception_policy(file.path())
        else {
            panic!("expected invalid selection: {names:?}")
        };
        assert!(error.source().is_some_and(|e| e.is::<SelectionError>()));
        let ConfigError::Interception { path, source } = error else {
            panic!("expected interception error")
        };
        assert_eq!(path, file.path());
        source
    };
    assert!(matches!(reject(&[]), SelectionError::Empty));
    for name in ["127.0.0.1:443", "127.0.0.1.:443", "[::1]:443"] {
        assert!(matches!(reject(&[name]), SelectionError::DnsNameRequired(raw) if raw == name));
    }
    let target_error = |name: &str| {
        let error = reject(&[name]);
        assert!(error.source().is_some_and(|e| e.is::<TargetError>()));
        let SelectionError::Target { raw, cause } = error else {
            panic!("expected target error for {name}")
        };
        assert_eq!(raw, name);
        cause
    };
    assert!(matches!(
        target_error("example.test"),
        TargetError::NotDecimalPort
    ));
    assert!(matches!(
        target_error("*.example.test:443"),
        TargetError::InvalidName
    ));
    assert!(matches!(
        target_error("example.test:0"),
        TargetError::PortRange(_)
    ));
    let malformed = "bad host:443";
    let error = reject(&[malformed]);
    assert!(
        error
            .source()
            .is_some_and(|e| e.is::<hyper::http::uri::InvalidUri>())
    );
    assert!(matches!(error, SelectionError::Uri {raw, ..} if raw == malformed));
    let duplicate = "EXAMPLE.test.:443";
    assert!(
        matches!(reject(&["example.test:443", duplicate]), SelectionError::Duplicate(raw) if raw == duplicate)
    );
}
