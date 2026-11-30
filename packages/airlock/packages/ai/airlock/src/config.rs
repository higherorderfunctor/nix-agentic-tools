// cspell:words serde
//! The strict JSON document for `serve --config`.
use std::{
    fs, io,
    net::IpAddr,
    path::{Path, PathBuf},
};

use serde::Deserialize;
use thiserror::Error;

/// Listener settings read by `serve --config`.
#[derive(Debug, Deserialize)]
#[cfg_attr(test, derive(schemars::JsonSchema))]
#[serde(deny_unknown_fields)]
pub struct Config {
    #[serde(deserialize_with = "listen_object")]
    #[cfg_attr(test, schemars(with = "Listen"))]
    pub listen: Listen,
}

#[derive(Debug, Deserialize)]
#[cfg_attr(test, derive(schemars::JsonSchema))]
#[serde(deny_unknown_fields)]
pub struct Listen {
    /// IPv4 or IPv6 loopback address.
    pub host: IpAddr,
    #[cfg_attr(test, schemars(range(min = 0, max = 65535)))]
    pub port: u16,
}

// Serde structs also accept positional arrays. Require a map and pass its entries
// directly to the derive so duplicate keys are not lost in an intermediate value.
fn listen_object<'de, D: serde::Deserializer<'de>>(de: D) -> Result<Listen, D::Error> {
    struct Object;
    impl<'de> serde::de::Visitor<'de> for Object {
        type Value = Listen;
        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("a listen object")
        }
        fn visit_map<A: serde::de::MapAccess<'de>>(self, map: A) -> Result<Listen, A::Error> {
            Listen::deserialize(serde::de::value::MapAccessDeserializer::new(map))
        }
    }
    de.deserialize_map(Object)
}

#[derive(Debug, Error)]
pub enum ConfigError {
    #[error("invalid config {path}")]
    Listen {
        path: PathBuf,
        #[source]
        source: crate::server::NonLoopback,
    },
    #[error("could not read config {path}")]
    Read {
        path: PathBuf,
        #[source]
        source: io::Error,
    },
    #[error("invalid config {path}: the root must be a JSON object")]
    Root { path: PathBuf },
    #[error("invalid config {path}")]
    Parse {
        path: PathBuf,
        #[source]
        source: serde_json::Error,
    },
}

impl Config {
    /// Read a strict JSON object for `serve`, rejecting non-loopback addresses before startup.
    pub fn read(path: &Path) -> Result<Self, ConfigError> {
        let content = fs::read_to_string(path).map_err(|source| ConfigError::Read {
            path: path.into(),
            source,
        })?;
        // A derived struct also accepts a positional array; the file format does not.
        if !content.trim_start().starts_with('{') {
            return Err(ConfigError::Root { path: path.into() });
        }
        let config: Self = serde_json::from_str(&content).map_err(|source| ConfigError::Parse {
            path: path.into(),
            source,
        })?;
        crate::server::require_loopback(config.listen.host).map_err(|source| {
            ConfigError::Listen {
                path: path.into(),
                source,
            }
        })?;
        Ok(config)
    }
}

#[cfg(test)]
#[test]
fn committed_config_schema_matches_generated_schema() {
    // Compiled in: the VM check runs this binary where the crate source is absent.
    const COMMITTED: &str = include_str!("../config.schema.json");
    let schema = serde_json::to_value(schemars::schema_for!(Config)).unwrap();
    if std::env::var_os("UPDATE_AIRLOCK_SCHEMA").is_some() {
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("config.schema.json");
        fs::write(path, format!("{schema:#}\n")).unwrap();
        return;
    }
    let committed: serde_json::Value = serde_json::from_str(COMMITTED).unwrap();
    assert_eq!(
        schema, committed,
        "regenerate: UPDATE_AIRLOCK_SCHEMA=1 cargo test --lib committed_config_schema_matches_generated_schema"
    );
}
