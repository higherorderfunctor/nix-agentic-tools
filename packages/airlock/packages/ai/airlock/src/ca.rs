// cspell:words rustix RWXG RWXO
//! `init` gives the CLI the public certificate path after creating or
//! validating the instance's CA in its private runtime directory.

mod directory;
mod error;
mod location;
mod material;
mod storage;

use std::{
    fs::{self, Metadata},
    os::unix::fs::MetadataExt as _,
    path::PathBuf,
};

use rustix::fs::Mode;

pub use error::{AncestorProblem, CaError, DirectoryProblem, PemLabel};
pub use location::{Instance, RuntimeBase};

const CA_CERTIFICATE: &str = "ca.pem";
const CA_KEY: &str = "ca.key";
const NON_OWNER_PERMISSIONS: Mode = Mode::RWXG.union(Mode::RWXO);

/// Creates `instance`'s local CA in its runtime directory under `base`, or
/// validates the pair already there, and returns the public certificate path.
///
/// An existing pair is accepted only when it belongs together, is signed by its
/// own key, is a currently valid CA, and keeps its key private. Anything else is
/// refused, never overwritten or trusted. The one exception is a key with no
/// certificate, which an interrupted init left behind and which is replaced.
pub fn init(base: &RuntimeBase, instance: &Instance) -> Result<PathBuf, CaError> {
    // Held until `init` returns, so concurrent inits run one at a time.
    let (path, _lock) = directory::create_and_lock(base, instance)?;

    let certificate_path = path.join(CA_CERTIFICATE);
    let key_path = path.join(CA_KEY);
    match (
        storage::read_existing(&certificate_path)?,
        storage::read_existing(&key_path)?,
    ) {
        (None, None) => material::create(&path)?,
        // The key is published before the certificate, and no client can trust
        // a CA whose certificate never appeared, so this key is the leftover of
        // an interrupted init and discarding it loses nothing.
        (None, Some(_)) => {
            fs::remove_file(&key_path).map_err(|source| CaError::io(&key_path, source))?;
            material::create(&path)?;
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

/// Use the filesystem's permission bits without its file type bits.
fn permission_mode(metadata: &Metadata) -> Mode {
    Mode::from_raw_mode(metadata.mode() as _)
}
