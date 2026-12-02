//! Turn the CLI instance name and environment into the path to its CA directory.

use std::{
    env,
    path::{Path, PathBuf},
    str::FromStr,
};

use super::CaError;
use crate::fs::{FsError, PrivateDirectory, WalkPolicy};

/// The validated path component that identifies a CA instance.
#[derive(Clone)]
pub struct Instance(String);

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
pub struct RuntimeBase(Base);

enum Base {
    /// `AIRLOCK_HOME`: runtime files go under `runtime/<instance>`.
    Home(PathBuf),
    /// `XDG_RUNTIME_DIR`: runtime files go under `airlock/<instance>`.
    Xdg(PathBuf),
}

impl RuntimeBase {
    /// `AIRLOCK_HOME` when it is set and non-empty, otherwise
    /// `XDG_RUNTIME_DIR`. Without either there is no base: a shared fallback
    /// such as `/tmp` would let another user claim the directory first.
    pub fn from_environment() -> Result<Self, CaError> {
        let set = |name| env::var_os(name).filter(|value| !value.is_empty());
        match (set("AIRLOCK_HOME"), set("XDG_RUNTIME_DIR")) {
            (Some(home), _) => Self::home(home.into()),
            (None, Some(runtime)) => Self::xdg(runtime.into()),
            (None, None) => Err(CaError::MissingRuntimeBase),
        }
    }

    pub fn home(path: PathBuf) -> Result<Self, CaError> {
        if path.is_absolute() {
            Ok(Self(Base::Home(path)))
        } else {
            Err(CaError::RelativeAirlockHome { path })
        }
    }

    pub fn xdg(path: PathBuf) -> Result<Self, CaError> {
        if path.is_absolute() {
            Ok(Self(Base::Xdg(path)))
        } else {
            Err(CaError::RelativeRuntimeDirectory { path })
        }
    }

    /// Create the private home components without making or changing the trusted parent.
    pub fn provision_home(&self, parent: &Path) -> Result<(), CaError> {
        let Base::Home(home) = &self.0 else {
            return Err(CaError::InvalidHomeParent {
                parent: parent.into(),
            });
        };
        let relative = home
            .strip_prefix(parent)
            .ok()
            .filter(|_| parent.is_absolute())
            .ok_or_else(|| CaError::InvalidHomeParent {
                parent: parent.into(),
            })?;
        let names: Vec<_> = relative
            .iter()
            .map(|name| {
                name.to_str()
                    .ok_or_else(|| FsError::InvalidName(name.into()))
            })
            .collect::<Result<_, _>>()?;
        PrivateDirectory::open(parent, &names, WalkPolicy::PRIVATE)?;
        Ok(())
    }

    pub(super) fn is_home(&self) -> bool {
        matches!(self.0, Base::Home(_))
    }

    /// The existing base and the two owned names the directory walker must descend.
    pub(super) fn components<'a>(&self, instance: &'a Instance) -> (&Path, [&'a str; 2]) {
        match &self.0 {
            Base::Home(home) => (home, ["runtime", &instance.0]),
            Base::Xdg(runtime) => (runtime, ["airlock", &instance.0]),
        }
    }
}
