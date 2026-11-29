// cspell:words rustix
//! Tell callers which directory failed and whether a policy or an I/O error stopped the walk.

use std::{
    io,
    path::{Path, PathBuf},
};
use thiserror::Error;

/// Why a directory cannot be used under the selected policy.
#[derive(Debug, Error, PartialEq, Eq)]
pub enum DirectoryProblem {
    #[error("has forbidden permission bits")]
    ForbiddenPermissions,
    #[error("is missing and may not be created")]
    Missing,
    #[error("is not owned by an allowed user")]
    OtherOwner,
    #[error("is a symbolic link")]
    Symlink,
}

/// A failed filesystem operation, invalid child name or directory policy refusal.
#[derive(Debug, Error)]
pub enum FsError {
    #[error("{path}")]
    DescriptorIo { path: PathBuf, source: io::Error },
    #[error("expected one directory name, got {0:?}")]
    InvalidName(PathBuf),
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error("{path} is not a regular file")]
    NotRegularFile { path: PathBuf },
    #[error("ancestor {path} {problem}")]
    UnsafeAncestor {
        path: PathBuf,
        problem: DirectoryProblem,
    },
    #[error("directory {path} {problem}")]
    UnsafeDirectory {
        path: PathBuf,
        problem: DirectoryProblem,
    },
}

/// rustix reports errno alone; retain the path for descriptor-relative operations.
pub(super) fn io_at(path: &Path, source: impl Into<io::Error>) -> FsError {
    FsError::DescriptorIo {
        path: path.into(),
        source: source.into(),
    }
}
