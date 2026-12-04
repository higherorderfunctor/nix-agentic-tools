// cspell:words rsplit serde thiserror
//! The strict JSON document for `serve --config`.
use std::{
    collections::{BTreeMap, BTreeSet},
    fmt, fs, io,
    net::IpAddr,
    path::{Path, PathBuf},
};

pub use crate::http::authority::TargetError;
use crate::{
    ca::{Authority, CaError, RuntimeBase},
    http::authority::ConnectTarget,
    tunnel::intercept::{InterceptError, Interceptor},
};
use serde::{
    Deserialize, Deserializer,
    de::{MapAccess, Visitor, value::MapAccessDeserializer},
};
use thiserror::Error;

/// Listener settings read by `serve --config`.
#[derive(Debug, Deserialize)]
#[cfg_attr(test, derive(schemars::JsonSchema))]
#[serde(deny_unknown_fields)]
pub struct Config {
    #[serde(deserialize_with = "listen_object")]
    #[cfg_attr(test, schemars(with = "Listen"))]
    pub listen: Listen,
    #[serde(default, deserialize_with = "interception_object")]
    #[cfg_attr(test, schemars(with = "Interception"))]
    interception: Option<Interception>,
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

#[derive(Debug, Deserialize)]
#[cfg_attr(test, derive(schemars::JsonSchema))]
#[serde(deny_unknown_fields)]
struct Interception {
    base: PathBuf,
    destinations: Vec<String>,
    instance: String,
    upstream_roots: Option<PathBuf>,
}

// Serde structs also accept positional arrays. Requiring a map here keeps
// duplicate keys visible to each derived deserializer.
fn object<'de, D, T>(d: D, expected: &'static str) -> Result<T, D::Error>
where
    D: Deserializer<'de>,
    T: Deserialize<'de>,
{
    struct Object<T>(&'static str, std::marker::PhantomData<T>);
    impl<'de, T: Deserialize<'de>> Visitor<'de> for Object<T> {
        type Value = T;
        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str(self.0)
        }
        fn visit_map<M: MapAccess<'de>>(self, map: M) -> Result<T, M::Error> {
            T::deserialize(MapAccessDeserializer::new(map))
        }
    }
    d.deserialize_map(Object(expected, std::marker::PhantomData))
}

fn listen_object<'de, D: Deserializer<'de>>(d: D) -> Result<Listen, D::Error> {
    object(d, "a listen object")
}

fn interception_object<'de, D: Deserializer<'de>>(d: D) -> Result<Option<Interception>, D::Error> {
    object(d, "an interception object").map(Some)
}

#[derive(Default)]
pub struct Selection(Option<Interceptor>);

impl Selection {
    pub(crate) fn interceptor(&self) -> Option<&Interceptor> {
        self.0.as_ref()
    }
}

#[derive(Debug, Error)]
pub enum SelectionError {
    #[error(transparent)]
    Ca(#[from] CaError),
    #[error("interception requires DNS-name:port destinations, got {0:?}")]
    DnsNameRequired(String),
    #[error("duplicate interception destination: {0}")]
    Duplicate(String),
    #[error("interception requires at least one destination")]
    Empty,
    #[error(transparent)]
    Interception(#[from] InterceptError),
    #[error("invalid interception destination {raw:?}")]
    Target {
        raw: String,
        #[source]
        cause: TargetError,
    },
    #[error("invalid interception destination URI {raw:?}")]
    Uri {
        raw: String,
        #[source]
        cause: hyper::http::uri::InvalidUri,
    },
}

#[derive(Debug, Error)]
pub enum ConfigError {
    #[error("invalid config {path}")]
    Interception {
        path: PathBuf,
        #[source]
        source: SelectionError,
    },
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
    /// Return the startup policy only after opening the configured CA, if any.
    pub fn interception_policy(&self, path: &Path) -> Result<Selection, ConfigError> {
        self.build_selection()
            .map_err(|source| ConfigError::Interception {
                path: path.into(),
                source,
            })
    }

    /// Validate the destinations and open the configured CA before returning the selection;
    /// without an `interception` object the selection is empty and no CA is opened.
    fn build_selection(&self) -> Result<Selection, SelectionError> {
        let mut selection = Selection::default();
        if let Some(config) = &self.interception {
            if config.destinations.is_empty() {
                return Err(SelectionError::Empty);
            }
            let mut destinations = BTreeMap::<String, BTreeSet<u16>>::new();
            for raw in &config.destinations {
                let uri = raw.parse().map_err(|cause| SelectionError::Uri {
                    raw: raw.clone(),
                    cause,
                })?;
                let target =
                    ConnectTarget::parse(&uri).map_err(|cause| SelectionError::Target {
                        raw: raw.clone(),
                        cause,
                    })?;
                let (host, port) = target
                    .dns_destination()
                    .filter(|(host, _)| {
                        !host
                            .rsplit('.')
                            .next()
                            .unwrap_or_default()
                            .bytes()
                            .all(|b| b.is_ascii_digit())
                    })
                    .ok_or_else(|| SelectionError::DnsNameRequired(raw.clone()))?;
                if !destinations
                    .entry(host.to_owned())
                    .or_default()
                    .insert(port)
                {
                    return Err(SelectionError::Duplicate(raw.clone()));
                }
            }
            let authority = Authority::open(
                &RuntimeBase::home(config.base.clone())?,
                &config.instance.parse()?,
            )?;
            selection.0 = Some(Interceptor::new(
                authority,
                destinations,
                config.upstream_roots.as_deref(),
            )?);
        }
        Ok(selection)
    }

    /// Read a strict JSON object for `serve`, rejecting non-loopback addresses before startup.
    pub fn read(path: &Path) -> Result<Self, ConfigError> {
        let config = Self::read_document(path)?;
        crate::server::require_loopback(config.listen.host).map_err(|source| {
            ConfigError::Listen {
                path: path.into(),
                source,
            }
        })?;
        Ok(config)
    }

    /// Read the same document for a listener bound to a gateway interface.
    #[cfg(target_os = "linux")]
    pub fn read_transparent(path: &Path) -> Result<Self, ConfigError> {
        Self::read_document(path)
    }

    fn read_document(path: &Path) -> Result<Self, ConfigError> {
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
