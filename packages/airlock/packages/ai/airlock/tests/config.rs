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
        (r#"{"listen":"localhost:80"}"#, "invalid socket address"),
        (
            r#"{"listen":"127.0.0.1:0","listen":"[::1]:0"}"#,
            "duplicate field `listen`",
        ),
        (
            r#"{"listen":"127.0.0.1:0","interception":{}}"#,
            "unknown field `interception`",
        ),
        (
            r#"{"listen":"127.0.0.1:0"} trailing"#,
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
