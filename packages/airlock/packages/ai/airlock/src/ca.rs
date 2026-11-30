// cspell:words rcgen Zeroizing
//! Create or check a private per-instance CA.

mod error;
mod location;
mod material;

use std::path::{Path, PathBuf};

use rcgen::{KeyPair, SigningKey};
use time::OffsetDateTime;
use zeroize::Zeroizing;

use crate::fs::{DirectoryProblem, ExistingFile, FsError, PrivateDirectory, WalkPolicy};

pub use error::{CaError, PemLabel};
pub use location::{Instance, RuntimeBase};
pub(crate) use material::CLOCK_SKEW;

const CA_CERTIFICATE: &str = "ca.pem";
const CA_KEY: &str = "ca.key";

#[derive(Clone, Copy)]
pub(crate) struct Validity {
    pub(crate) start: OffsetDateTime,
    pub(crate) end: OffsetDateTime,
}

impl Validity {
    pub(crate) fn contains(self, now: OffsetDateTime) -> bool {
        self.start < now && now < self.end
    }
}

/// A checked CA certificate and its matching in-memory signer.
pub struct Authority {
    certificate_path: PathBuf,
    certificate_der: Vec<u8>,
    pub(crate) validity: Validity,
    key: Zeroizing<KeyPair>,
}

impl Authority {
    /// Load an existing pair without creating directories or repairing partial material.
    pub fn open(base: &RuntimeBase, instance: &Instance) -> Result<Self, CaError> {
        let directory = open_directory(base, instance, WalkPolicy::EXISTING_PRIVATE)?;
        let certificate = directory.read_existing(CA_CERTIFICATE)?.ok_or_else(|| {
            CaError::MissingCertificate {
                path: directory.path().join(CA_CERTIFICATE),
            }
        })?;
        Self::load(&directory, &certificate)
    }

    /// For open and init, validate the certificate and key in the locked directory as an authority.
    fn load(directory: &PrivateDirectory, certificate: &ExistingFile) -> Result<Self, CaError> {
        let certificate_path = directory.path().join(CA_CERTIFICATE);
        let key_path = directory.path().join(CA_KEY);
        let key = directory
            .read_existing(CA_KEY)?
            .ok_or_else(|| CaError::MissingKey {
                certificate_path: certificate_path.clone(),
                key_path: key_path.clone(),
            })?;
        material::validate(&certificate_path, certificate, &key_path, &key)
    }

    pub fn certificate_path(&self) -> &Path {
        &self.certificate_path
    }

    pub fn certificate_der(&self) -> &[u8] {
        &self.certificate_der
    }

    /// Expose signing without exposing serialization of the private key.
    pub fn signing_key(&self) -> &impl SigningKey {
        &*self.key
    }
}

/// For open and init, return the locked instance directory under `base` using the given walk policy.
fn open_directory(
    base: &RuntimeBase,
    instance: &Instance,
    policy: WalkPolicy,
) -> Result<PrivateDirectory, CaError> {
    let (parent, children) = base.components(instance);
    let directory = match PrivateDirectory::open(parent, &children, policy) {
        // Only AIRLOCK_HOME has operator instructions for a missing base.
        Err(FsError::UnsafeAncestor {
            path,
            problem: DirectoryProblem::Missing,
        }) if base.is_home() => {
            return Err(CaError::MissingAirlockHome { path });
        }
        result => result?,
    };
    Ok(directory.lock()?)
}

/// Creates `instance`'s local CA in its runtime directory under `base`, or
/// validates the pair already there, and returns the public certificate path.
///
/// An existing pair is accepted only when it belongs together, is signed by its
/// own key, is a currently valid CA, and keeps its key private. Anything else is
/// refused, never overwritten or trusted. The one exception is a key with no
/// certificate, which an interrupted init left behind and which is replaced.
pub fn init(base: &RuntimeBase, instance: &Instance) -> Result<PathBuf, CaError> {
    let directory = open_directory(base, instance, WalkPolicy::PRIVATE)?;
    if let Some(certificate) = directory.read_existing(CA_CERTIFICATE)? {
        return Ok(Authority::load(&directory, &certificate)?.certificate_path);
    }
    // A key published without its certificate cannot have been trusted yet.
    if directory.read_existing(CA_KEY)?.is_some() {
        directory.remove(CA_KEY)?;
    }
    material::create(&directory)?;
    Ok(directory.path().join(CA_CERTIFICATE))
}
