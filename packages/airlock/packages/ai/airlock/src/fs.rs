//! Open private directories for callers that must reject access by other users.
//! Callers choose a base and owned names, then lock the verified directory.

mod directory;
mod error;
mod policy;

pub use directory::PrivateDirectory;
pub use error::{DirectoryProblem, FsError};
pub use policy::WalkPolicy;
