// cspell:words serde
//! The strict JSON document for `serve --config`.
use std::{
    fs, io,
    net::SocketAddr,
    path::{Path, PathBuf},
};

use serde::Deserialize;
use thiserror::Error;

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Config {
    pub listen: SocketAddr,
}

#[derive(Debug, Error)]
pub enum ConfigError {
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
    pub fn read(path: &Path) -> Result<Self, ConfigError> {
        let content = fs::read_to_string(path).map_err(|source| ConfigError::Read {
            path: path.into(),
            source,
        })?;
        // A derived struct also accepts a positional array; the file format does not.
        if !content.trim_start().starts_with('{') {
            return Err(ConfigError::Root { path: path.into() });
        }
        serde_json::from_str(&content).map_err(|source| ConfigError::Parse {
            path: path.into(),
            source,
        })
    }
}
