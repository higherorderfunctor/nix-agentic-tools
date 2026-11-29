//! `init` gives the CLI the public certificate path after creating or
//! validating the instance's CA in its private runtime directory.

mod error;
mod location;
mod material;

use std::path::PathBuf;

use crate::fs::{DirectoryProblem, FsError, PrivateDirectory, WalkPolicy};

pub use error::{CaError, PemLabel};
pub use location::{Instance, RuntimeBase};

const CA_CERTIFICATE: &str = "ca.pem";
const CA_KEY: &str = "ca.key";

/// Creates `instance`'s local CA in its runtime directory under `base`, or
/// validates the pair already there, and returns the public certificate path.
///
/// An existing pair is accepted only when it belongs together, is signed by its
/// own key, is a currently valid CA, and keeps its key private. Anything else is
/// refused, never overwritten or trusted. The one exception is a key with no
/// certificate, which an interrupted init left behind and which is replaced.
pub fn init(base: &RuntimeBase, instance: &Instance) -> Result<PathBuf, CaError> {
    let (parent, children) = base.components(instance);
    let directory = match PrivateDirectory::open(parent, &children, WalkPolicy::PRIVATE) {
        // Only AIRLOCK_HOME has operator instructions for a missing base.
        Err(FsError::UnsafeAncestor {
            path,
            problem: DirectoryProblem::Missing,
        }) if matches!(base, RuntimeBase::Home(_)) => {
            return Err(CaError::MissingAirlockHome { path });
        }
        result => result?,
    }
    .lock()?;
    let certificate_path = directory.path().join(CA_CERTIFICATE);
    let key_path = directory.path().join(CA_KEY);
    match (
        directory.read_existing(CA_CERTIFICATE)?,
        directory.read_existing(CA_KEY)?,
    ) {
        (None, key) => {
            // A key published without its certificate cannot have been trusted yet.
            if key.is_some() {
                directory.remove(CA_KEY)?;
            }
            material::create(&directory)?;
        }
        (Some(certificate), Some(key)) => {
            material::validate(&certificate_path, &certificate, &key_path, &key)?;
        }
        (Some(_), None) => {
            return Err(CaError::MissingKey {
                certificate_path,
                key_path,
            });
        }
    }

    Ok(certificate_path)
}
