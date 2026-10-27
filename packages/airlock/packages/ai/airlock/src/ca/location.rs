//! Turn the CLI instance name and environment into the path CA init uses.

use std::{
    env,
    path::{Path, PathBuf},
    str::FromStr,
};

use super::CaError;

/// The validated path component CA init uses to identify an instance.
#[derive(Clone)]
pub struct Instance(String);

impl Default for Instance {
    fn default() -> Self {
        Self("default".to_owned())
    }
}

impl FromStr for Instance {
    type Err = CaError;

    fn from_str(name: &str) -> Result<Self, CaError> {
        if !name.is_empty() && name.bytes().all(is_instance_name_byte) {
            Ok(Self(name.to_owned()))
        } else {
            Err(CaError::InvalidInstanceName)
        }
    }
}

/// Allow ASCII letters, digits, `_` and `-` so the name is one path component
/// and cannot be `.`, `..` or contain `/`.
fn is_instance_name_byte(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-')
}

/// The directory an instance's runtime files go under.
pub enum RuntimeBase {
    /// `AIRLOCK_HOME`: any directory, so its ancestors are checked before use.
    Home(PathBuf),
    /// `XDG_RUNTIME_DIR`: the user's own runtime directory, trusted as it is.
    Xdg(PathBuf),
}

impl RuntimeBase {
    /// `AIRLOCK_HOME` when it is set and non-empty, otherwise
    /// `XDG_RUNTIME_DIR`. Without either there is no base: a shared fallback
    /// such as `/tmp` would let another user claim the directory first.
    pub fn from_environment() -> Result<Self, CaError> {
        let set = |name| env::var_os(name).filter(|value| !value.is_empty());
        match (set("AIRLOCK_HOME"), set("XDG_RUNTIME_DIR")) {
            // A relative base would be resolved against each process's working
            // directory, so `ca init` and `serve` could find different CAs.
            (Some(home), _) if Path::new(&home).is_absolute() => Ok(Self::Home(home.into())),
            (Some(home), _) => Err(CaError::RelativeAirlockHome { path: home.into() }),
            (None, Some(runtime)) if Path::new(&runtime).is_absolute() => {
                Ok(Self::Xdg(runtime.into()))
            }
            (None, Some(runtime)) => Err(CaError::RelativeRuntimeDirectory {
                path: runtime.into(),
            }),
            (None, None) => Err(CaError::MissingRuntimeBase),
        }
    }

    /// `instance`'s runtime directory below this base.
    pub(super) fn instance_directory(&self, instance: &Instance) -> PathBuf {
        match self {
            Self::Home(home) => home.join("runtime").join(&instance.0),
            Self::Xdg(runtime) => runtime.join("airlock").join(&instance.0),
        }
    }
}
