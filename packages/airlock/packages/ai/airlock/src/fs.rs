// cspell:words rustix zeroize Zeroizing
//! Open private directories for callers that must reject access by other users.
//! Callers choose a base and owned names, then lock, read or publish within the verified directory.

mod directory;
mod error;
mod policy;
mod storage;

pub use directory::PrivateDirectory;
pub use error::{DirectoryProblem, FsError};
pub use policy::WalkPolicy;

/// Bytes and permission bits from one open file. Dropping the bytes wipes the buffer.
pub struct ExistingFile {
    pub bytes: zeroize::Zeroizing<Vec<u8>>,
    pub mode: rustix::fs::Mode,
}
