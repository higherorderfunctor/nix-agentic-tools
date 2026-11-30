use std::fs;

use airlock::config::{Config, ConfigError};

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
            "unknown field `interception`",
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
